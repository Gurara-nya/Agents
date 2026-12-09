import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/shared_clock.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/room_controller.dart';
import '../../state/process_parse.dart';
import '../../state/turn_process.dart';
import '../context/approval_card.dart';
import '../process/process_views.dart';
import '../process/turn_detail.dart';
import '../windows/app_windows.dart';
import '../widgets/fit_text.dart';
import '../widgets/bounded_scroll.dart';
import '../widgets/common.dart';
import '../widgets/markdown_text.dart';

String fmtDuration(int? ms) {
  if (ms == null) return '';
  if (ms < 1000) return '${(ms / 1000).toStringAsFixed(1)} 秒';
  final s = ms ~/ 1000;
  if (s < 60) return '$s 秒';
  if (s < 3600) return '${s ~/ 60} 分 ${s % 60} 秒';
  return '${s ~/ 3600} 小时 ${(s % 3600) ~/ 60} 分';
}

String fmtCount(num n) {
  if (n < 1000) return '$n';
  if (n < 1000000) return '${(n / 1000).toStringAsFixed(n < 10000 ? 1 : 0)}k';
  return '${(n / 1000000).toStringAsFixed(1)}M';
}

/// 进度稿里的 `行内代码` 用等宽字体显示。
List<InlineSpan> _rich(BuildContext context, String text, {double size = 12.5}) {
  final c = context.colors;
  final parts = text.split('`');
  return [
    for (var i = 0; i < parts.length; i++)
      if (parts[i].isNotEmpty)
        i.isOdd
            ? TextSpan(text: parts[i], style: monoStyle(context, size: size - 1, color: c.text))
            : TextSpan(text: parts[i]),
  ];
}

String _hms(DateTime? t) {
  if (t == null) return '';
  final l = t.toLocal();
  return '${two(l.hour)}:${two(l.minute)}:${two(l.second)}';
}

const _accessLabels = {
  'read-only': '只读',
  'workspace-write': '可写工作区',
  'danger-full-access': '完全访问',
  'inherit': '继承',
};

const _attrLabels = {
  'command': '命令',
  'cwd': '目录',
  'path': '路径',
  'locations': '位置',
  'server': 'MCP 服务',
  'tool': '工具',
  'toolName': '工具',
  'exitCode': '退出码',
  'decision': '决定',
  'action': '操作',
  'configuredCwd': '配置目录',
  'processCwd': '进程目录',
  'nativeCwd': '原生目录',
  'fromModel': '原模型',
  'toModel': '新模型',
  'files': '文件',
  'additions': '新增行',
  'deletions': '删除行',
  'model': '模型',
  'vendor': '厂商',
};

/// 成员回合的“工作过程”：默认一行摘要；进行中时显示当前步骤与最新的中途输出；
/// 展开后按分组列出计划、公开进度、工具（可看输出）、审批、文件变更与用量。
class ProcessCard extends StatefulWidget {
  const ProcessCard({super.key, required this.room, required this.message});

  final RoomController room;
  final Message message;

  @override
  State<ProcessCard> createState() => _ProcessCardState();
}

class _ProcessCardState extends State<ProcessCard> {
  late TurnProcess _p;
  bool _listeningClock = false;

  void _onClockTick() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _bind();
  }

  void _bind() {
    final ref = widget.message.processRef!;
    _p = widget.room.process(ref.turnKey, initialSummary: ref.summary);
    unawaited(_p.ensurePanel());
  }

  @override
  void didUpdateWidget(ProcessCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldKey = oldWidget.message.processRef?.turnKey;
    final newRef = widget.message.processRef;
    if (!identical(oldWidget.room, widget.room) || oldKey != newRef?.turnKey) {
      _bind();
    } else if (newRef?.summary != null) {
      _p.adoptSummary(newRef!.summary!);
    }
  }

  @override
  void dispose() {
    if (_listeningClock) {
      SharedClock.instance.removeListener(_onClockTick);
      _listeningClock = false;
    }
    super.dispose();
  }

  void _syncClock(bool live) {
    if (live && !_listeningClock) {
      SharedClock.instance.addListener(_onClockTick);
      _listeningClock = true;
    } else if (!live && _listeningClock) {
      SharedClock.instance.removeListener(_onClockTick);
      _listeningClock = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(listenable: _p, builder: (context, _) => _build(context));
  }

  Widget _build(BuildContext context) {
    final c = context.colors;
    final ink = memberStyle(widget.message.authorId).ink(c.isDark);
    final panel = _p.panel;
    final sum = _p.summary;
    _syncClock(panel?.run.live ?? sum?.live ?? false);
    if (panel == null) {
      if (sum != null && sum.availability != 'none') {
        final live = sum.live;
        final elapsed = live && sum.startedAt != null
            ? DateTime.now().difference(sum.startedAt!).inMilliseconds
            : sum.durationMs;
        final parts = <String>[
          if (sum.counts.tools > 0) '${sum.counts.tools} 个工具',
          if (sum.counts.toolsFailed > 0) '${sum.counts.toolsFailed} 个失败',
          if (sum.counts.approvalsPending > 0) '待审批',
          if (sum.counts.filesChanged > 0) '${sum.counts.filesChanged} 个文件变更' else if (sum.counts.changes > 0) '${sum.counts.changes} 处变更',
        ];
        return Pressable(
          onTap: () => unawaited(_p.ensurePanel().then((_) => _p.setExpanded(true))),
          pressScale: 0.99,
          builder: (context, hi, _) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: [
                Icon(Icons.chevron_right_rounded, size: 16, color: hi ? c.text : c.textTertiary),
                const SizedBox(width: 2),
                Text('工作过程', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: hi ? c.text : c.textSecondary)),
                if (parts.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: FitText(parts.join(' · '), style: TextStyle(fontSize: 12, color: c.textTertiary)),
                  ),
                ],
                const SizedBox(width: 8),
                if (live) ...[
                  SizedBox(width: 10, height: 10, child: CircularProgressIndicator(strokeWidth: 1.5, color: ink)),
                  const SizedBox(width: 6),
                ],
                if (elapsed != null) Text(fmtDuration(elapsed), style: monoStyle(context, size: 11, color: c.textTertiary)),
              ],
            ),
          ),
        );
      }
      return _p.error == null
          ? SizedBox(
              height: 22,
              child: Row(children: [
                Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
                Text('工作过程', style: TextStyle(fontSize: 12.5, color: c.textTertiary)),
              ]),
            )
          : const SizedBox.shrink();
    }
    if (panel.run.availability == 'none' && panel.groups.isEmpty) return const SizedBox.shrink();
    final run = panel.run;
    final open = _p.expanded;
    final live = run.live;
    final elapsed = live && run.startedAt != null
        ? DateTime.now().difference(run.startedAt!).inMilliseconds
        : run.durationMs;
    final liveStatus = live ? turnStatus(context, widget.message, _p) : null;
    // 实时状态已经显示「待审批」时，摘要里不再重复一遍。
    final summary = _summary(panel, c, omitWaiting: liveStatus?.$1 == '待审批');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Pressable(
          onTap: () => _p.setExpanded(!open),
          pressScale: 0.99,
          builder: (context, hi, _) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            // 窄（手机小窗、分屏）时：进行中的回合不再显示计时（状态已经说明在进行），状态文字可以省略，避免整行溢出。
            child: LayoutBuilder(builder: (context, box) {
              final tight = box.maxWidth < 360;
              // 不够一行放下时，摘要（几个工具、几处变更）换到第二行完整显示，而不是被状态和按钮挤成省略号。
              final twoLine = box.maxWidth < 520 && summary.isNotEmpty;
              final header = Row(
              children: [
                AnimatedRotation(
                  turns: open ? 0.25 : 0,
                  duration: Motion.medium,
                  curve: Motion.emphasized,
                  child: Icon(Icons.chevron_right_rounded, size: 16, color: hi ? c.text : c.textTertiary),
                ),
                const SizedBox(width: 2),
                Text(
                  '工作过程',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: hi ? c.text : c.textSecondary),
                ),
                if (summary.isNotEmpty && !twoLine) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text.rich(
                      TextSpan(children: summary),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: c.textTertiary),
                    ),
                  ),
                ],
                const SizedBox(width: 8),
                if (twoLine) const Spacer(),
                if (liveStatus != null) ...[
                  SizedBox(width: 10, height: 10, child: CircularProgressIndicator(strokeWidth: 1.5, color: liveStatus.$2)),
                  const SizedBox(width: 6),
                  Flexible(
                    child: FitText(liveStatus.$1, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: liveStatus.$2)),
                  ),
                  const SizedBox(width: 6),
                  StopTurnButton(
                    memberId: widget.message.authorId,
                    roomId: widget.room.roomId,
                    turnKey: widget.message.processRef?.turnKey,
                    compact: true,
                  ),
                  const SizedBox(width: 6),
                ],
                if (!(tight && live))
                  Text(
                    live ? fmtDuration(elapsed) : (run.failed ? '未完成' : fmtDuration(elapsed)),
                    style: monoStyle(context, size: 11, color: run.failed ? c.warning : c.textTertiary),
                  ),
                const SizedBox(width: 2),
                IconAction(
                  icon: Icons.open_in_full_rounded,
                  size: 24,
                  iconSize: 13,
                  tooltip: '完整过程：时间线、回复、指令、文件',
                  onTap: () {
                    final n = widget.room.byId(widget.message.id);
                    if (n != null) openTurnDetail(context, room: widget.room, message: n);
                  },
                ),
              ],
              );
              if (!twoLine) return header;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  header,
                  Padding(
                    padding: const EdgeInsets.only(left: 18, top: 1),
                    child: Text.rich(
                      TextSpan(children: summary),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: c.textTertiary),
                    ),
                  ),
                ],
              );
            }),
          ),
        ),
        AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topLeft,
          child: open
              ? _Body(p: _p, room: widget.room, ink: ink)
              : live
                  ? _LiveLine(p: _p, ink: ink)
                  : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }

  List<InlineSpan> _summary(ProcessPanel panel, AppColors c, {bool omitWaiting = false}) {
    final parts = <InlineSpan>[];
    void add(String text, [Color? color]) {
      if (parts.isNotEmpty) parts.add(const TextSpan(text: ' · '));
      parts.add(TextSpan(text: text, style: color == null ? null : TextStyle(color: color)));
    }

    final tools = panel.group('tools');
    if (tools != null) {
      final failed = tools.countOf((s) => s.isBad);
      add('${tools.count} 个工具');
      if (failed > 0) add('$failed 个失败', c.danger);
    }
    final approvals = panel.group('approvals');
    if (approvals != null) {
      final waiting = approvals.countOf((s) => s.isLive);
      if (waiting == 0) {
        add('${approvals.count} 次审批');
      } else if (!omitWaiting) {
        add('待审批', c.warning);
      }
    }
    final changes = panel.group('changes');
    if (changes != null) add('${changes.count} 处变更');
    if (parts.isEmpty && panel.group('progress') != null) add('公开进度');
    if (panel.run.availability == 'legacy') add('旧记录');
    return parts;
  }
}

/// 折叠且进行中：当前步骤 + 最新一段公开进度（中途输出）。
class _LiveLine extends StatelessWidget {
  const _LiveLine({required this.p, required this.ink});
  final TurnProcess p;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final cur = p.current;
    final narration = p.latestNarration;
    final text = narration == null ? null : p.textOf(narration.id)?.trim();
    if (cur == null && text == null) return const SizedBox(width: double.infinity);
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 4, 0, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (cur != null)
            Row(
              children: [
                _StatusIcon(status: cur.status, ink: ink, size: 13),
                const SizedBox(width: 7),
                Flexible(
                  child: FitText(cur.title, style: cur.group == 'tools'
                        ? monoStyle(context, size: 11.5, color: c.textSecondary)
                        : TextStyle(fontSize: 12, color: c.textSecondary)),
                ),
                if (cur.group == 'approvals') ...[
                  const SizedBox(width: 6),
                  Text('等你审批', style: TextStyle(fontSize: 11.5, color: c.warning, fontWeight: FontWeight.w500)),
                ],
              ],
            ),
          if (text != null && text.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(top: 5),
              padding: const EdgeInsets.only(left: 9),
              decoration: BoxDecoration(border: Border(left: BorderSide(color: ink.withValues(alpha: 0.4), width: 2))),
              child: Text.rich(
                TextSpan(children: _rich(context, text)),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, height: 1.5, color: c.textTertiary),
              ),
            ),
        ],
      ),
    );
  }
}

class _Body extends StatelessWidget {
  const _Body({required this.p, required this.room, required this.ink});
  final TurnProcess p;
  final RoomController room;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final panel = p.panel!;
    final run = panel.run;
    final groups = [
      for (final g in panel.groups)
        if (g.id != 'run' || p.stepsOf('run').any((s) => s.kind != 'setup' && s.kind != 'execution' || s.status.isBad)) g,
    ];
    return Container(
      margin: const EdgeInsets.only(top: 4, left: 7),
      padding: const EdgeInsets.fromLTRB(12, 4, 0, 4),
      decoration: BoxDecoration(border: Border(left: BorderSide(color: c.divider, width: 1.5))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _RunMeta(run: run),
          if (run.limited) _Note('步骤或输出超过记录上限，部分细节未保存。', c.warning),
          if (run.availability == 'legacy') _Note('这是旧回合，只保留了当时的工具事实。', c.textTertiary),
          if (!p.stepsLoaded && p.error == null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: TypingDots(color: c.textTertiary, size: 4),
            ),
          for (final g in groups) _GroupSection(p: p, room: room, group: g, ink: ink),
        ],
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text, this.color);
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 2, bottom: 4),
        child: Text(text, style: TextStyle(fontSize: 11.5, color: color)),
      );
}

class _RunMeta extends StatelessWidget {
  const _RunMeta({required this.run});
  final ProcessRun run;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = run.agentSettings ?? const {};
    final bits = [
      ?run.model,
      if (s['reasoningEffort'] is String) '思考 ${s['reasoningEffort']}',
      if (s['agyMode'] is String) '模式 ${s['agyMode']}',
      if (s['accessMode'] is String) _accessLabels[s['accessMode']] ?? '${s['accessMode']}',
      if (run.startedAt != null) '开始于 ${_hms(run.startedAt)}',
    ];
    final cwd = run.cwd;
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(bits.join(' · '), style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
          if (cwd != null && cwd.isNotEmpty)
            PathText(cwd, style: monoStyle(context, size: 10.5, color: c.textTertiary)),
        ],
      ),
    );
  }
}

class _GroupSection extends StatelessWidget {
  const _GroupSection({required this.p, required this.room, required this.group, required this.ink});
  final TurnProcess p;
  final RoomController room;
  final ProcessGroup group;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final open = p.groupOpen(group.id);
    final live = group.countOf((s) => s.isLive);
    final bad = group.countOf((s) => s.isBad);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Pressable(
          onTap: () => p.setGroupOpen(group.id, !open),
          pressScale: 0.99,
          builder: (context, hi, _) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                AnimatedRotation(
                  turns: open ? 0.25 : 0,
                  duration: Motion.fast,
                  child: Icon(Icons.chevron_right_rounded, size: 14, color: c.textTertiary),
                ),
                const SizedBox(width: 3),
                Text(
                  group.title,
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: hi ? c.text : c.textSecondary),
                ),
                const SizedBox(width: 6),
                Text('${group.count}', style: monoStyle(context, size: 10.5, color: c.textTertiary)),
                const Spacer(),
                if (live > 0)
                  Text(group.id == 'approvals' ? '等待中' : '进行中',
                      style: TextStyle(fontSize: 11, color: group.id == 'approvals' ? c.warning : ink))
                else if (bad > 0)
                  Text('$bad 个未通过', style: TextStyle(fontSize: 11, color: c.danger)),
              ],
            ),
          ),
        ),
        AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topLeft,
          child: open && p.stepsLoaded
              ? Padding(
                  padding: const EdgeInsets.only(left: 17, bottom: 4),
                  child: switch (group.id) {
                    'plan' => _PlanList(p: p, ink: ink),
                    'progress' => _ProgressList(p: p, ink: ink),
                    'usage' => _UsageList(p: p),
                    _ => Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final s in p.stepsOf(group.id))
                            if (group.id == 'approvals' || s.parentId == null || p.steps.every((x) => x.id != s.parentId || x.group != s.group))
                              _StepRow(p: p, room: room, step: s, ink: ink),
                        ],
                      ),
                  },
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

class _PlanList extends StatelessWidget {
  const _PlanList({required this.p, required this.ink});
  final TurnProcess p;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final items = p.plan;
    if (items.isEmpty) {
      final s = p.stepsOf('plan').lastOrNull;
      final text = s == null ? null : p.textOf(s.id);
      return Text(text ?? '计划尚未公开', style: TextStyle(fontSize: 12.5, height: 1.55, color: c.textSecondary));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final item in items)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: item.done
                      ? Icon(Icons.check_circle_rounded, size: 14, color: c.success.withValues(alpha: 0.85))
                      : item.active
                          ? SizedBox(width: 14, height: 14, child: Padding(padding: const EdgeInsets.all(2), child: CircularProgressIndicator(strokeWidth: 1.6, color: ink)))
                          : Icon(Icons.radio_button_unchecked_rounded, size: 14, color: c.textTertiary),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    item.text,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.5,
                      color: item.done ? c.textTertiary : (item.active ? c.text : c.textSecondary),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 公开进度：厂商公开的摘要和成员的阶段性说明（中途输出），按时间排列。
class _ProgressList extends StatelessWidget {
  const _ProgressList({required this.p, required this.ink});
  final TurnProcess p;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final steps = [
      for (final s in p.stepsOf('progress'))
        if (s.kind != 'activity' || p.stepsOf('progress').every((x) => x.kind == 'activity')) s,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final s in steps)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 58,
                  child: Text(_hms(s.startedAt), style: monoStyle(context, size: 10.5, color: c.textTertiary)),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (s.kind == 'summary' || s.kind == 'toolProgress')
                        Text(s.kind == 'summary' ? '摘要' : s.title,
                            style: TextStyle(fontSize: 11, color: c.textTertiary, fontWeight: FontWeight.w500)),
                      MarkdownText(
                        (p.textOf(s.id) ?? s.title).trim(),
                        fontSize: 12.5,
                        color: c.textSecondary,
                        caretColor: s.status.isLive ? ink : null,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _UsageList extends StatelessWidget {
  const _UsageList({required this.p});
  final TurnProcess p;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final lines = <String>[];
    for (final s in p.stepsOf('usage')) {
      final a = s.attributes;
      int? n(String k) => (a[k] as num?)?.toInt();
      switch (s.kind) {
        case 'tokens':
          final input = n('inputTokens'), cached = n('cachedInputTokens') ?? n('cachedReadTokens'), output = n('outputTokens');
          final cachedWrite = n('cachedWriteTokens');
          final reasoning = n('reasoningOutputTokens'), total = n('totalTokens');
          lines.add([
            if (input != null) '输入 ${fmtCount(input)}${cached != null && cached > 0 ? '（缓存 ${fmtCount(cached)}）' : ''}',
            if (cachedWrite != null && cachedWrite > 0) '缓存写入 ${fmtCount(cachedWrite)}',
            if (output != null) '输出 ${fmtCount(output)}${reasoning != null && reasoning > 0 ? '（含推理 ${fmtCount(reasoning)}）' : ''}',
            if (total != null) '合计 ${fmtCount(total)} tokens',
          ].join(' · '));
        case 'context':
          final used = n('used'), size = n('size');
          if (used != null && size != null && size > 0) {
            lines.add('上下文 ${(used * 100 / size).round()}%（${fmtCount(used)} / ${fmtCount(size)}）');
          }
        case 'response':
          final chars = n('characters');
          lines.add('最终答复 ${chars ?? '-'} 字');
        default:
          lines.add(s.title);
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final l in lines)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text(l, style: TextStyle(fontSize: 12, color: c.textSecondary)),
          ),
      ],
    );
  }
}

class _StepRow extends StatelessWidget {
  const _StepRow({required this.p, required this.room, required this.step, required this.ink});
  final TurnProcess p;
  final RoomController room;
  final ProcessStep step;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = step;
    final open = p.stepOpen(s) || (s.group == 'approvals' && s.status.isLive);
    final mono = s.group == 'tools' || s.group == 'changes';
    final duration = s.durationMs ?? (s.attributes['durationMs'] as num?)?.toInt();
    final exit = s.attributes['exitCode'];
    final approval = s.group == 'tools'
        ? p.steps.where((x) => x.group == 'approvals' && x.parentId == s.id).lastOrNull
        : null;
    final meta = [
      if (approval != null) approval.status.isLive ? '待审批' : (approval.status == StepStatus.done ? '已批准' : approval.status.label),
      if (exit != null && exit != 0) 'exit $exit',
      if (duration != null && !s.status.isLive) fmtDuration(duration),
    ].join(' · ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Pressable(
          onTap: s.hasDetail ? () => p.setStepOpen(s, !open) : null,
          pressScale: 0.99,
          builder: (context, hi, _) => Container(
            padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 4),
            decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(6)),
            child: Row(
              children: [
                _StatusIcon(status: s.status, ink: ink, size: 13),
                const SizedBox(width: 8),
                Expanded(
                  child: FitText(
                    s.title,
                    style: mono
                        ? monoStyle(context, size: 11.5, color: c.text)
                        : TextStyle(fontSize: 12.5, color: c.text),
                  ),
                ),
                if (meta.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Text(
                    meta,
                    style: TextStyle(
                      fontSize: 11,
                      color: approval?.status.isLive == true || (exit != null && exit != 0) ? c.warning : c.textTertiary,
                    ),
                  ),
                ],
                if (s.hasDetail)
                  AnimatedRotation(
                    turns: open ? 0.25 : 0,
                    duration: Motion.fast,
                    child: Icon(Icons.chevron_right_rounded, size: 14, color: c.textTertiary),
                  ),
              ],
            ),
          ),
        ),
        AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topLeft,
          child: open
              ? Padding(
                  padding: const EdgeInsets.only(left: 21, top: 2, bottom: 6),
                  child: _StepDetail(p: p, room: room, step: s),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

class _StepDetail extends StatelessWidget {
  const _StepDetail({required this.p, required this.room, required this.step});
  final TurnProcess p;
  final RoomController room;
  final ProcessStep step;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = step;
    final attrs = [
      for (final e in s.attributes.entries)
        if (_attrLabels.containsKey(e.key) && '${e.value}'.isNotEmpty && !(e.key == 'command' && e.value == s.title))
          MapEntry(_attrLabels[e.key]!, '${e.value}'),
    ];
    final detail = p.details[s.id];
    final failed = detail == null && p.failedDetails.contains(s.id);
    if (s.hasText && detail == null && !failed) {
      // 宿主默认展开的步骤不会经过 setStepOpen，这里补读一次全文。
      WidgetsBinding.instance.addPostFrameCallback((_) => p.ensureDetail(s));
    }
    final action = actionOf(s);
    if (action != null && action.isCommand && !failed) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          TerminalBlock(
            command: action.command!,
            cwd: action.cwd,
            exitCode: action.exitCode,
            durationMs: action.durationMs,
            status: s.status,
            output: detail?.text,
            loading: s.hasText && detail == null,
            truncated: s.truncated,
            onLoadMore: detail?.nextOffset != null ? () => p.loadDetail(s.id, more: true) : null,
          ),
          if (s.group == 'approvals' && s.status.isLive) ApprovalActions(room: room, approvalId: s.attr('approvalId')),
        ],
      );
    }
    final files = detail == null || detail.text.isEmpty
        ? const <DiffFile>[]
        : (s.group == 'changes' || action?.kind == ActionKind.edit ? parseDiffFiles(detail.text) : const <DiffFile>[]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (attrs.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Wrap(
              spacing: 12,
              runSpacing: 2,
              children: [
                for (final a in attrs)
                  Text.rich(
                    TextSpan(children: [
                      TextSpan(text: '${a.key} ', style: TextStyle(color: c.textTertiary)),
                      TextSpan(text: a.value, style: monoStyle(context, size: 11, color: c.textSecondary)),
                    ]),
                    style: const TextStyle(fontSize: 11),
                  ),
              ],
            ),
          ),
        if (failed)
          TextButton(onPressed: () => p.loadDetail(s.id), child: const Text('读取输出失败 · 重试'))
        else if (s.hasText && detail == null)
          TypingDots(color: c.textTertiary, size: 4),
        if (detail != null && detail.text.isNotEmpty)
          s.group == 'approvals' && CollapsibleApprovalText.shouldCollapse(detail.text)
              ? CollapsibleApprovalText(text: detail.text, prefix: r'$ ')
              : files.any((f) => f.patch.isNotEmpty)
                  ? DiffFilesView(files: files, initiallyOpen: true)
                  : _Output(text: detail.text, live: s.status.isLive),
        if (detail?.nextOffset != null)
          TextButton(onPressed: () => p.loadDetail(s.id, more: true), child: const Text('继续加载输出')),
        if (s.truncated) _Note('输出超过上限，后面的内容未保存。', c.textTertiary),
        if (s.group == 'approvals' && s.status.isLive) ApprovalActions(room: room, approvalId: s.attr('approvalId')),
      ],
    );
  }
}

class _Output extends StatelessWidget {
  const _Output({required this.text, required this.live});
  final String text;
  final bool live;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(10)),
      // 像终端一样贴着最新输出；手机上不嵌套滚动（见 BoundedScrollArea）。
      child: BoundedScrollArea(
        maxHeight: 240,
        tail: true,
        padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
        child: AnsiText(text),
      ),
    );
  }
}

class _StatusIcon extends StatelessWidget {
  const _StatusIcon({required this.status, required this.ink, this.size = 14});
  final StepStatus status;
  final Color ink;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: size,
      height: size,
      child: switch (status) {
        StepStatus.running || StepStatus.pending => Padding(
            padding: EdgeInsets.all(size * 0.12),
            child: CircularProgressIndicator(strokeWidth: 1.5, color: ink),
          ),
        StepStatus.waiting => Icon(Icons.front_hand_rounded, size: size, color: c.warning),
        StepStatus.done => Icon(Icons.check_rounded, size: size, color: c.success),
        StepStatus.failed || StepStatus.rejected => Icon(Icons.close_rounded, size: size, color: c.danger),
        StepStatus.cancelled => Icon(Icons.block_rounded, size: size - 1, color: c.textTertiary),
        StepStatus.expired || StepStatus.uncertain => Icon(Icons.help_outline_rounded, size: size, color: c.warning),
      },
    );
  }
}
