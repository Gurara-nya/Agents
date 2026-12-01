import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/file_links.dart';
import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/process_parse.dart';
import '../../state/room_controller.dart';
import '../../state/turn_process.dart';
import '../chat/member_call_views.dart' show callIcon;
import '../context/diff_view.dart';
import '../widgets/bounded_scroll.dart';
import '../widgets/common.dart';

/// 工作过程的通用渲染：终端输出（ANSI 颜色）、逐文件差异、步骤图标与一行摘要、用量。
/// 时间线里的“工作过程”卡、流程视图的成员卡片和详情面板共用。

String fmtMs(int? ms) {
  if (ms == null) return '';
  if (ms < 1000) return '${(ms / 1000).toStringAsFixed(1)} 秒';
  final s = ms ~/ 1000;
  if (s < 60) return '$s 秒';
  if (s < 3600) return '${s ~/ 60} 分 ${s % 60} 秒';
  return '${s ~/ 3600} 小时 ${(s % 3600) ~/ 60} 分';
}

String fmtTokens(num n) {
  if (n < 1000) return '$n';
  if (n < 1000000) return '${(n / 1000).toStringAsFixed(n < 10000 ? 1 : 0)}k';
  return '${(n / 1000000).toStringAsFixed(1)}M';
}

String hms(DateTime? t) {
  if (t == null) return '';
  final l = t.toLocal();
  return '${two(l.hour)}:${two(l.minute)}:${two(l.second)}';
}

// ---------------------------------------------------------------------------
// 终端
// ---------------------------------------------------------------------------

const _ansiDark = [
  Color(0xFF5C6370), Color(0xFFFF6B6B), Color(0xFF4ADE80), Color(0xFFFACC15),
  Color(0xFF60A5FA), Color(0xFFE879F9), Color(0xFF22D3EE), Color(0xFFD1D5DB),
  Color(0xFF7F8794), Color(0xFFFF8A8A), Color(0xFF86EFAC), Color(0xFFFDE047),
  Color(0xFF93C5FD), Color(0xFFF0ABFC), Color(0xFF67E8F9), Color(0xFFF3F4F6),
];
const _ansiLight = [
  Color(0xFF1F2328), Color(0xFFCF222E), Color(0xFF1A7F37), Color(0xFF9A6700),
  Color(0xFF0969DA), Color(0xFF8250DF), Color(0xFF1B7C83), Color(0xFF6E7781),
  Color(0xFF57606A), Color(0xFFA40E26), Color(0xFF116329), Color(0xFF7D4E00),
  Color(0xFF0550AE), Color(0xFF6639BA), Color(0xFF136061), Color(0xFF8C959F),
];

/// 带 ANSI 颜色的等宽文本。
class AnsiText extends StatelessWidget {
  const AnsiText(this.text, {super.key, this.size = 11.5, this.maxLines, this.selectable = true});
  final String text;
  final double size;
  final int? maxLines;
  final bool selectable;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final palette = c.isDark ? _ansiDark : _ansiLight;
    final base = monoStyle(context, size: size, color: c.textSecondary);
    final spans = [
      for (final s in parseAnsi(text.trimRight()))
        TextSpan(
          text: s.text,
          style: s.plain
              ? null
              : TextStyle(
                  color: s.rgb != null ? Color(s.rgb!) : (s.fg != null ? palette[s.fg!] : null),
                  fontWeight: s.bold ? FontWeight.w700 : null,
                  decoration: s.underline ? TextDecoration.underline : null,
                ).merge(s.dim ? TextStyle(color: c.textTertiary) : null),
        ),
    ];
    final span = TextSpan(style: base, children: spans);
    return selectable && maxLines == null
        ? SelectableText.rich(span)
        : Text.rich(span, maxLines: maxLines, overflow: maxLines == null ? null : TextOverflow.ellipsis);
  }
}

/// 一条命令：`$ 命令`、目录、退出码、用时，下面是输出（贴着最新一行，带颜色）。
class TerminalBlock extends StatefulWidget {
  const TerminalBlock({
    super.key,
    required this.command,
    this.cwd,
    this.exitCode,
    this.durationMs,
    this.status = StepStatus.done,
    this.output,
    this.loading = false,
    this.truncated = false,
    this.onLoadMore,
    this.initiallyOpen = true,
    this.maxOutputHeight = 260,
    this.label,
  });

  final String command;
  final String? cwd;
  final int? exitCode;
  final int? durationMs;
  final StepStatus status;
  final String? output;
  final bool loading;
  final bool truncated;
  final VoidCallback? onLoadMore;
  final bool initiallyOpen;
  final double maxOutputHeight;

  /// 命令前的提示（默认 `$`；圆桌工具用服务名）。
  final String? label;

  @override
  State<TerminalBlock> createState() => _TerminalBlockState();
}

class _TerminalBlockState extends State<TerminalBlock> {
  late bool _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final w = widget;
    final failed = w.status.isBad || (w.exitCode != null && w.exitCode != 0);
    final hasOutput = (w.output?.trim().isNotEmpty ?? false) || w.loading;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(10),
        border: failed ? Border.all(color: c.danger.withValues(alpha: 0.35)) : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Pressable(
            onTap: hasOutput ? () => setState(() => _open = !_open) : null,
            pressScale: 0.995,
            builder: (context, hi, _) => Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Text(w.label ?? r'$', style: monoStyle(context, size: 12, color: c.accent, weight: FontWeight.w600)),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          w.command,
                          maxLines: _open ? 6 : 1,
                          overflow: TextOverflow.ellipsis,
                          style: monoStyle(context, size: 12, color: c.text),
                        ),
                        if (w.cwd != null && w.cwd!.isNotEmpty)
                          Text(w.cwd!, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 10.5, color: c.textTertiary)),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (w.status.isLive)
                    SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.5, color: c.accent))
                  else if (w.exitCode != null)
                    Tag('exit ${w.exitCode}', color: w.exitCode == 0 ? c.success : c.danger, mono: true)
                  else if (failed)
                    Tag(w.status.label, color: c.danger),
                  if (w.durationMs != null && !w.status.isLive) ...[
                    const SizedBox(width: 6),
                    Text(fmtMs(w.durationMs), style: monoStyle(context, size: 10.5, color: c.textTertiary)),
                  ],
                  IconAction(
                    icon: Icons.content_copy_rounded,
                    size: 24,
                    iconSize: 12,
                    tooltip: '复制命令',
                    onTap: () => Clipboard.setData(ClipboardData(text: w.command)),
                  ),
                  if (hasOutput)
                    AnimatedRotation(
                      turns: _open ? 0.25 : 0,
                      duration: Motion.fast,
                      child: Icon(Icons.chevron_right_rounded, size: 16, color: hi ? c.text : c.textTertiary),
                    ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topLeft,
            child: !_open || !hasOutput
                ? const SizedBox(width: double.infinity)
                : Container(
                    decoration: BoxDecoration(border: Border(top: BorderSide(color: c.divider))),
                    child: w.output == null || w.output!.isEmpty
                        ? Padding(padding: const EdgeInsets.all(10), child: TypingDots(color: c.textTertiary, size: 4))
                        : BoundedScrollArea(
                            maxHeight: w.maxOutputHeight,
                            tail: true,
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                AnsiText(w.output!),
                                if (w.onLoadMore != null)
                                  TextButton(onPressed: w.onLoadMore, child: const Text('继续加载输出')),
                                if (w.truncated)
                                  Text('输出超过上限，后面的内容未保存。', style: TextStyle(fontSize: 11, color: c.textTertiary)),
                              ],
                            ),
                          ),
                  ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 逐文件差异
// ---------------------------------------------------------------------------

/// 文件清单：类型、路径、+/- 行数；点开看这个文件的差异。
class DiffFilesView extends StatefulWidget {
  const DiffFilesView({super.key, required this.files, this.initiallyOpen = false, this.maxDiffHeight = 360});
  final List<DiffFile> files;
  final bool initiallyOpen;
  final double maxDiffHeight;

  @override
  State<DiffFilesView> createState() => _DiffFilesViewState();
}

class _DiffFilesViewState extends State<DiffFilesView> {
  late final Set<int> _open = {if (widget.initiallyOpen && widget.files.length == 1) 0};

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final files = widget.files;
    final add = files.fold(0, (a, f) => a + f.additions), del = files.fold(0, (a, f) => a + f.deletions);
    return Container(
      decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(10)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (files.length > 1)
            Padding(
              padding: const EdgeInsets.fromLTRB(11, 8, 11, 2),
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(text: '${files.length} 个文件  ', style: TextStyle(color: c.textSecondary)),
                  TextSpan(text: '+$add', style: TextStyle(color: c.success)),
                  const TextSpan(text: ' '),
                  TextSpan(text: '−$del', style: TextStyle(color: c.danger)),
                ]),
                style: monoStyle(context, size: 11),
              ),
            ),
          for (var i = 0; i < files.length; i++) ...[
            FileRow(
              path: files[i].path,
              kind: files[i].kind,
              additions: files[i].additions,
              deletions: files[i].deletions,
              oldPath: files[i].oldPath,
              open: _open.contains(i),
              onTap: files[i].patch.isEmpty ? null : () => setState(() => _open.contains(i) ? _open.remove(i) : _open.add(i)),
            ),
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.emphasized,
              alignment: Alignment.topLeft,
              child: _open.contains(i) && files[i].patch.isNotEmpty
                  ? Container(
                      margin: const EdgeInsets.fromLTRB(6, 0, 6, 6),
                      child: BoundedScrollArea(maxHeight: widget.maxDiffHeight, child: DiffView(diff: files[i].patch)),
                    )
                  : const SizedBox(width: double.infinity),
            ),
          ],
        ],
      ),
    );
  }
}

/// 一行文件：类型图标、目录（淡）+ 文件名、增删行数，可选右侧操作区（预览/下载/打开位置）。
class FileRow extends StatelessWidget {
  const FileRow({
    super.key,
    required this.path,
    this.kind,
    this.ops = const {},
    this.additions = 0,
    this.deletions = 0,
    this.oldPath,
    this.open = false,
    this.trailing,
    this.onTap,
    this.onSecondaryTapDown,
  });

  final String path;
  final FileChangeKind? kind;
  final Set<FileOp> ops;
  final int additions;
  final int deletions;
  final String? oldPath;
  final bool open;
  final Widget? trailing;
  final VoidCallback? onTap;
  final GestureTapDownCallback? onSecondaryTapDown;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final norm = path.replaceAll(r'\', '/');
    final i = norm.lastIndexOf('/');
    final dir = i <= 0 ? '' : '${norm.substring(0, i)}/';
    final name = i < 0 ? norm : norm.substring(i + 1);
    final visual = fileVisualOf(name);
    final (IconData icon, Color tint) = switch (kind) {
      FileChangeKind.add => (Icons.add_box_outlined, c.success),
      FileChangeKind.delete => (Icons.indeterminate_check_box_outlined, c.danger),
      FileChangeKind.rename => (Icons.drive_file_rename_outline_rounded, c.info),
      FileChangeKind.modify => (Icons.edit_note_rounded, c.warning),
      null => ops.any((o) => o != FileOp.read)
          ? (Icons.edit_note_rounded, c.warning)
          : (visual.icon, visual.color(c.isDark)),
    };
    final row = Pressable(
      onTap: onTap,
      pressScale: 0.995,
      builder: (context, hi, _) => Container(
        padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
        decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(8)),
        child: Row(
          children: [
            Icon(icon, size: 15, color: tint),
            const SizedBox(width: 8),
            Expanded(
              child: Text.rich(
                TextSpan(children: [
                  if (oldPath != null) TextSpan(text: '${oldPath!} → ', style: TextStyle(color: c.textTertiary)),
                  TextSpan(text: dir, style: TextStyle(color: c.textTertiary)),
                  TextSpan(text: name, style: TextStyle(color: c.text, fontWeight: FontWeight.w500)),
                ]),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle(context, size: 11.5),
              ),
            ),
            for (final o in ops)
              if (kind == null)
                Padding(padding: const EdgeInsets.only(left: 4), child: Tag(o.label, color: o == FileOp.read ? c.textTertiary : c.warning)),
            if (additions > 0 || deletions > 0) ...[
              const SizedBox(width: 8),
              if (additions > 0) Text('+$additions', style: monoStyle(context, size: 11, color: c.success)),
              if (additions > 0 && deletions > 0) const SizedBox(width: 4),
              if (deletions > 0) Text('−$deletions', style: monoStyle(context, size: 11, color: c.danger)),
            ],
            if (trailing != null) ...[
              const SizedBox(width: 4),
              trailing!,
            ],
            if (onTap != null)
              AnimatedRotation(
                turns: open ? 0.25 : 0,
                duration: Motion.fast,
                child: Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
              ),
          ],
        ),
      ),
    );
    return onSecondaryTapDown == null ? row : GestureDetector(onSecondaryTapDown: onSecondaryTapDown, child: row);
  }
}

// ---------------------------------------------------------------------------
// 步骤图标与一行摘要
// ---------------------------------------------------------------------------

IconData stepIcon(ProcessStep s) {
  if ((s.attributes['tool'] ?? s.attributes['toolName']) == 'send_message') {
    if (CallIntentInfo.parse(s.attributes['callIntent']) case final intent?) return callIcon(intent);
  }
  final a = actionOf(s);
  if (a != null) {
    return switch (a.kind) {
      ActionKind.execute => Icons.terminal_rounded,
      ActionKind.read => Icons.description_outlined,
      ActionKind.edit => Icons.edit_note_rounded,
      ActionKind.search => Icons.search_rounded,
      ActionKind.fetch => Icons.cloud_download_outlined,
      ActionKind.delete => Icons.delete_outline_rounded,
      ActionKind.move => Icons.drive_file_move_outline,
      ActionKind.think => Icons.psychology_outlined,
      ActionKind.mcp => Icons.hub_outlined,
      ActionKind.other => Icons.build_outlined,
    };
  }
  return switch ((s.group, s.kind)) {
    (_, 'roundtableAction') => switch (s.attributes['tool'] as String?) {
        'minutes_append' => Icons.edit_note_rounded,
        'board_upsert_item' || 'board_set_focus' => Icons.view_kanban_outlined,
        'artifact_publish' => Icons.inventory_2_outlined,
        'send_message' => Icons.send_outlined,
        _ => Icons.hub_outlined,
      },
    (_, 'narration') => Icons.chat_bubble_outline_rounded,
    (_, 'summary') => Icons.auto_awesome_outlined,
    (_, 'toolProgress') => Icons.timelapse_rounded,
    (_, 'activity') => Icons.psychology_outlined,
    ('plan', _) => Icons.checklist_rounded,
    ('approvals', _) => Icons.front_hand_outlined,
    ('changes', _) => Icons.difference_outlined,
    (_, 'modelChange') => Icons.swap_horiz_rounded,
    (_, 'compaction') => Icons.compress_rounded,
    (_, 'sessionInfo') => Icons.badge_outlined,
    (_, 'availableCommands') => Icons.terminal_rounded,
    (_, 'notice') => Icons.notifications_none_rounded,
    ('run', _) => Icons.play_circle_outline_rounded,
    _ => Icons.radio_button_unchecked_rounded,
  };
}

/// 步骤的一行摘要（流程卡片、详情时间线的标题行）。[nameOf] 把成员 ID 换成名字（点名其他成员时用）。
String stepHeadline(TurnProcess p, ProcessStep s, {String Function(String id)? nameOf}) {
  String firstLine(String? t) {
    final line = (t ?? '').trim().split('\n').firstWhere((l) => l.trim().isNotEmpty, orElse: () => '').trim();
    return line.replaceAll('`', '');
  }

  // 成员之间的点名：send_message 带 intent 时写“质疑 Sol”“向 Sol 求助”，而不是工具名。
  if ((s.attributes['tool'] ?? s.attributes['toolName']) == 'send_message') {
    if (CallIntentInfo.parse(s.attributes['callIntent']) case final intent?) {
      final ids = [for (final id in (s.attributes['targetMemberIds'] as List?) ?? const []) if (id is String) id];
      return intent.phrase(ids.isEmpty ? '成员' : ids.map(nameOf ?? (id) => id).join('、'));
    }
  }

  if (s.kind == 'narration' || s.kind == 'summary') {
    final t = firstLine(p.textOf(s.id) ?? s.preview);
    return t.isEmpty ? s.title : t;
  }
  if (s.kind == 'sessionInfo') {
    final title = (s.attributes['title'] as String?)?.trim() ?? '';
    return title.isEmpty ? s.title : '${s.title}：$title';
  }
  if (s.kind == 'availableCommands') {
    final n = (s.attributes['commandCount'] as num?)?.toInt();
    return n == null ? s.title : '${s.title}（$n 条）';
  }
  if (s.kind == 'notice') {
    final t = firstLine(p.textOf(s.id) ?? s.preview);
    return t.isEmpty ? s.title : '${s.title}：$t';
  }
  if (s.kind == 'plan') {
    final items = TurnProcess.parsePlan(p.textOf(s.id) ?? s.preview ?? '');
    if (items.isEmpty) return s.title;
    final done = items.where((i) => i.done).length;
    final active = items.where((i) => i.active).firstOrNull;
    return '计划 $done/${items.length}${active == null ? '' : ' · ${active.text}'}';
  }
  if (s.group == 'approvals') {
    var what = firstLine(p.textOf(s.id) ?? s.preview);
    if (what.isEmpty && s.parentId != null) {
      // 正文还没读取时，用所属工具的命令。
      final parent = p.steps.where((x) => x.id == s.parentId).firstOrNull;
      final a = parent == null ? null : actionOf(parent);
      what = a?.command ?? parent?.title ?? '';
    }
    if (s.status.isLive) return what.isEmpty ? '等待审批' : '等待审批：$what';
    final decision = s.attributes['decision'];
    return what.isEmpty ? '${s.title}${decision == null ? '' : ' · $decision'}' : '${s.title}：$what';
  }
  if (s.group == 'changes') {
    final fullText = p.details[s.id]?.text;
    final previewText = s.preview != null && !s.preview!.startsWith('…') && !s.preview!.endsWith('…') ? s.preview : null;
    final text = fullText ?? previewText;
    final structured = s.attributes['files'];
    final files = structured is List
        ? [for (final f in structured) if (f is Map) DiffFile.fromJson(f.cast<String, Object?>())]
        : (text == null ? const <DiffFile>[] : parseDiffFiles(text));
    if (files.isEmpty || (files.length == 1 && files.single.name.isEmpty)) {
      final add = (s.attributes['additions'] as num?)?.toInt() ?? 0;
      final del = (s.attributes['deletions'] as num?)?.toInt() ?? 0;
      if (add > 0 || del > 0) {
        final stats = [if (add > 0) '+$add', if (del > 0) '−$del'].join(' ');
        return '${s.title} $stats';
      }
      final rawFiles = s.attributes['files'];
      final n = rawFiles is num
          ? rawFiles.toInt()
          : (rawFiles is List ? (rawFiles.isNotEmpty ? rawFiles.length : null) : (s.attributes['fileCount'] as num?)?.toInt());
      return n == null ? s.title : '${s.title} · $n 个文件';
    }
    final add = files.fold(0, (a, f) => a + f.additions), del = files.fold(0, (a, f) => a + f.deletions);
    final stats = [if (add > 0) '+$add', if (del > 0) '−$del'].join(' ');
    return files.length == 1
        ? '${files.single.kind.label} ${files.single.name}${stats.isEmpty ? '' : ' $stats'}'
        : '${files.length} 个文件${stats.isEmpty ? '' : ' $stats'}';
  }
  final a = actionOf(s);
  if (a != null) {
    if (a.kind == ActionKind.mcp) return '${a.server ?? 'mcp'} · ${a.tool ?? s.title}';
    if (a.isCommand) return a.command!;
    if (a.paths.isNotEmpty) return '${s.title} · ${a.paths.first.split(RegExp(r'[\\/]')).last}${a.paths.length > 1 ? ' 等 ${a.paths.length} 个' : ''}';
  }
  return s.title;
}

/// 步骤状态图标：进行中转圈、等待审批举手、完成打勾、失败打叉。
class StepStatusIcon extends StatelessWidget {
  const StepStatusIcon({super.key, required this.status, required this.ink, this.size = 14});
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

// ---------------------------------------------------------------------------
// 用量
// ---------------------------------------------------------------------------

/// 用量的紧凑写法：“14.2k tokens · 上下文 25%”。
String usageLine(TurnUsage u) => [
      if (u.tokens != null) '${fmtTokens(u.tokens!)} tokens',
      if (u.contextRatio != null) '上下文 ${(u.contextRatio! * 100).round()}%',
    ].join(' · ');

/// 用量明细：输入（缓存）、输出（推理）、合计、上下文。
class UsageDetail extends StatelessWidget {
  const UsageDetail({super.key, required this.usage});
  final TurnUsage usage;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final u = usage;
    Widget chip(String label, String value, [Color? tint]) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            color: c.isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Text.rich(
            TextSpan(children: [
              TextSpan(text: '$label ', style: TextStyle(color: c.textTertiary)),
              TextSpan(text: value, style: monoStyle(context, size: 11.5, color: tint ?? c.text, weight: FontWeight.w500)),
            ]),
            style: const TextStyle(fontSize: 11.5),
          ),
        );
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        if (u.input != null) chip('输入', fmtTokens(u.input!)),
        if (u.cachedRead != null && u.cachedRead! > 0)
          chip('缓存读取', fmtTokens(u.cachedRead!))
        else if (u.cached != null && u.cached! > 0)
          chip('缓存', fmtTokens(u.cached!)),
        if (u.cachedWrite != null && u.cachedWrite! > 0) chip('缓存写入', fmtTokens(u.cachedWrite!)),
        if (u.output != null)
          chip(
            '输出',
            u.reasoning != null && u.reasoning! > 0
                ? '${fmtTokens(u.output!)}（含推理 ${fmtTokens(u.reasoning!)}）'
                : fmtTokens(u.output!),
          ),
        if (u.tokens != null) chip('合计', fmtTokens(u.tokens!), c.accent),
        if (u.contextRatio != null)
          chip(
            '上下文',
            '${(u.contextRatio! * 100).round()}%${u.contextUsed != null && u.contextSize != null ? '（${fmtTokens(u.contextUsed!)}/${fmtTokens(u.contextSize!)}）' : ''}',
          ),
        if (u.responseChars != null) chip('答复', '${u.responseChars} 字'),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 审批
// ---------------------------------------------------------------------------

/// 过程里的待审批：保留运行时返回的全部权限选项（允许一次 / 始终允许 / 拒绝一次 / 始终拒绝）。
class ApprovalActions extends StatelessWidget {
  const ApprovalActions({super.key, required this.room, required this.approvalId});
  final RoomController room;
  final String? approvalId;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: room,
      builder: (context, _) {
        final c = context.colors;
        final a = room.approvals.where((x) => x.id == approvalId).firstOrNull;
        if (a == null || !a.isPending) return const SizedBox.shrink();
        final ordered = [
          ...a.options.where((o) => !o.kind.isAllow),
          ...a.options.where((o) => o.kind == PermissionKind.allowAlways),
          ...a.options.where((o) => o.kind == PermissionKind.allowOnce),
        ];
        Widget button(PermissionOption o) {
          final primary = o.kind == PermissionKind.allowOnce;
          final accentSubtle = o.kind == PermissionKind.allowAlways;
          return Pressable(
            onTap: () => unawaited(AppScope.read(context).resolveApproval(a, o.id).catchError((Object e) {
              if (context.mounted) {
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('提交失败：$e')));
              }
            })),
            pressScale: 0.94,
            // 注意不要给 Container 设 alignment：在 Wrap 里那会让每个按钮撑满整行，变成三条通栏大按钮。
            builder: (context, hi, _) => AnimatedContainer(
              duration: Motion.fast,
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: primary
                    ? Color.lerp(c.accent, Colors.white, hi ? 0.12 : 0)
                    : accentSubtle
                        ? c.accent.withValues(alpha: hi ? 0.22 : 0.13)
                        : (hi ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.07) : Colors.black.withValues(alpha: 0.05))),
                borderRadius: BorderRadius.circular(14),
                border: accentSubtle ? Border.all(color: c.accent.withValues(alpha: 0.4)) : null,
              ),
              child: Align(
                widthFactor: 1,
                child: Text(
                  o.label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: primary ? FontWeight.w600 : FontWeight.w500,
                    color: primary ? Colors.white : (accentSubtle ? c.accent : c.text),
                  ),
                ),
              ),
            ),
          );
        }

        return Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [for (final o in ordered) button(o)],
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// 单卡片停止任务按钮 & 步骤结构化入参提取
// ---------------------------------------------------------------------------

/// 卡片上的精准“停止任务”按钮：按 roomId + memberId + turnKey 停止当前或排队中的回合。
class StopTurnButton extends StatefulWidget {
  const StopTurnButton({
    super.key,
    required this.memberId,
    required this.roomId,
    this.turnKey,
    this.compact = false,
  });

  final String memberId;
  final String roomId;
  final String? turnKey;
  final bool compact;

  @override
  State<StopTurnButton> createState() => _StopTurnButtonState();
}

class _StopTurnButtonState extends State<StopTurnButton> {
  bool _stopping = false;

  Future<void> _stop() async {
    if (_stopping) return;
    setState(() => _stopping = true);
    final app = AppScope.read(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await app.cancelTurn(widget.memberId, roomId: widget.roomId, turnKey: widget.turnKey);
      messenger?.showSnackBar(SnackBar(content: Text('已让 ${app.nameOf(widget.memberId)} 停止这一轮回复')));
    } on Object catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text('停止失败：$e')));
    } finally {
      if (mounted) setState(() => _stopping = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: _stopping ? null : _stop,
      tooltip: '停止这一轮回复（已经输出的内容会保留）',
      pressScale: 0.93,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: EdgeInsets.symmetric(horizontal: widget.compact ? 6 : 9, vertical: widget.compact ? 2.5 : 4.5),
        decoration: BoxDecoration(
          color: c.danger.withValues(alpha: hi ? 0.22 : 0.13),
          borderRadius: BorderRadius.circular(widget.compact ? 7 : 9),
          border: Border.all(color: c.danger.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_stopping)
              SizedBox(width: 10, height: 10, child: CircularProgressIndicator(strokeWidth: 1.4, color: c.danger))
            else
              Icon(Icons.stop_circle_outlined, size: widget.compact ? 12 : 14, color: c.danger),
            const SizedBox(width: 4),
            Text(
              _stopping ? '正在停止' : (widget.compact ? '停止' : '停止回复'),
              style: TextStyle(fontSize: widget.compact ? 10.5 : 11.5, fontWeight: FontWeight.w500, color: c.danger),
            ),
          ],
        ),
      ),
    );
  }
}

/// 从步骤属性中提取结构化入参 / 语义参数（MCP arguments、搜索词、命令子动作、模型变更等），便于详情页清晰展示。
List<(String label, String value)> stepArgumentEntries(ProcessStep s) {
  final a = s.attributes;
  final out = <(String, String)>[];
  void add(String k, Object? v) {
    if (v == null) return;
    final text = '$v'.trim();
    if (text.isEmpty) return;
    out.add((k, text));
  }

  if (s.kind == 'modelChange') {
    add('原模型', a['fromModel']);
    add('新模型', a['toModel']);
  }
  if (a['server'] is String && a['tool'] is String) {
    add('MCP 工具', '${a['server']} · ${a['tool']}');
  }
  if (a['inputSummary'] is String) {
    add('输入摘要', a['inputSummary']);
  }
  final rawArgs = a['arguments'];
  Map<Object?, Object?>? parsedArgs;
  if (rawArgs is Map) {
    parsedArgs = rawArgs;
  } else if (rawArgs is String) {
    final trimmed = rawArgs.trim();
    if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) parsedArgs = decoded;
      } on Object {
        // 截断后的非完整 JSON 直接按摘要字符串展示。
      }
    }
  }
  if (parsedArgs != null) {
    const keyLabels = {
      'title': '标题',
      'status': '状态',
      'to': '目标成员',
      'targetMemberIds': '目标成员',
      'ownerId': '负责人',
      'kind': '类别',
      'path': '文件路径',
      'query': '查询词',
      'pattern': '匹配模式',
      'goal': '目标',
      'summary': '摘要',
      'body': '内容',
      'bullets': '要点',
      'boardItemId': '关联卡片',
      'focusItemId': '聚焦卡片',
      'artifactId': '关联产物',
      'milestoneId': '里程碑',
      'id': 'ID',
    };
    for (final e in parsedArgs.entries.take(8)) {
      final v = e.value;
      final formatted = v is List ? v.join('、') : '$v';
      if (formatted.trim().isEmpty) continue;
      add(keyLabels[e.key] ?? '${e.key}', formatted.length > 180 ? '${formatted.substring(0, 180)}…' : formatted);
    }
  } else if (rawArgs is String && rawArgs.trim().isNotEmpty) {
    add('参数', rawArgs.length > 240 ? '${rawArgs.substring(0, 240)}…' : rawArgs);
  }
  if (parsedArgs == null) {
    if (a['targetMemberIds'] is List && (a['targetMemberIds'] as List).isNotEmpty) {
      add('目标成员', (a['targetMemberIds'] as List).join('、'));
    }
    if (a['boardItemId'] is String) add('关联卡片', a['boardItemId']);
    if (a['artifactId'] is String) add('关联产物', a['artifactId']);
    if (a['milestoneId'] is String) add('里程碑', a['milestoneId']);
  }
  if (a['resultSummary'] is String) {
    add('结果摘要', a['resultSummary']);
  }
  final cmdActions = a['commandActions'];
  if (cmdActions is List && cmdActions.isNotEmpty) {
    final labels = <String>[];
    for (final item in cmdActions.take(6)) {
      if (item is Map) {
        final t = item['type'] as String?;
        final target = item['path'] ?? item['query'] ?? item['name'] ?? item['command'];
        if (target != null && '$target'.isNotEmpty) {
          labels.add('${t == 'read' ? '读' : t == 'search' ? '搜' : t ?? '动作'} $target');
        }
      }
    }
    if (labels.isNotEmpty) add('识别动作', labels.join(' · '));
  }
  return out;
}
