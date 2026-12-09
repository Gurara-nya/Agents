import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform, Process;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/file_links.dart';
import '../../core/motion.dart';
import '../../core/syntax.dart';
import '../../core/theme.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../sheets/file_preview_sheet.dart';
import 'common.dart';
import 'fit_text.dart';
import 'toast.dart';

/// 轻量 Markdown：段落、标题、列表、勾选项、引用、行内代码、加粗、文件/网页链接胶囊和带高亮的代码块。
/// 流式输出时传入 [caretColor]，在文字末尾显示闪烁光标。
class MarkdownText extends StatefulWidget {
  const MarkdownText(this.source, {super.key, this.caretColor, this.color, this.fontSize = 14,
    this.room, this.memberId, this.projectId, this.cwd, this.turnKey, this.scrollable = false, this.footer});
  final bool scrollable;
  final Widget? footer;
  final RoomController? room;
  final String? memberId;
  final String? projectId;
  final String? cwd;
  final String? turnKey;

  final String source;
  final Color? caretColor;
  final Color? color;
  final double fontSize;

  @override
  State<MarkdownText> createState() => _MarkdownTextState();
}

/// 解析和排版结果按（正文、颜色、字号、主题）缓存：上层重建（流式输出时整张卡片每帧都在刷新）
/// 而正文没变时，返回同一个组件实例，Flutter 会直接跳过整棵子树——不重新解析、不重新排版。
class _MarkdownTextState extends State<MarkdownText> {
  _MarkdownBody? _body;
  Object? _key;

  @override
  Widget build(BuildContext context) {
    final w = widget;
    final key = (w.source, w.caretColor, w.color, w.fontSize, w.scrollable, w.footer, context.colors);
    if (_body == null || key != _key) {
      _key = key;
      _body = _MarkdownBody(w.source, caretColor: w.caretColor, color: w.color, fontSize: w.fontSize,
          scrollable: w.scrollable, footer: w.footer);
    }
    return _FileSource(source: w, child: _body!);
  }
}

class _FileSource extends InheritedWidget {
  const _FileSource({required this.source, required super.child});
  final MarkdownText source;
  @override
  bool updateShouldNotify(_FileSource old) => source.room != old.source.room ||
      source.memberId != old.source.memberId || source.projectId != old.source.projectId ||
      source.cwd != old.source.cwd || source.turnKey != old.source.turnKey;
}

class _MarkdownBody extends StatelessWidget {
  const _MarkdownBody(this.source, {this.caretColor, this.color, this.fontSize = 14, required this.scrollable, this.footer});

  final String source;
  final Color? caretColor;
  final Color? color;
  final double fontSize;
  final bool scrollable;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final base = TextStyle(
      fontFamily: AppFonts.family,
      fontFamilyFallback: AppFonts.fallback,
      fontSize: fontSize,
      height: 1.62,
      color: color ?? c.text,
    );
    final blocks = _parse(source);
    if (scrollable) {
      return ListView.builder(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        itemCount: blocks.length + (footer == null ? 0 : 1),
        itemBuilder: (context, i) {
          if (i == blocks.length) return footer!;
          final tight = i > 0 && blocks[i] is _ListItem && blocks[i - 1] is _ListItem;
          return Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : (tight ? 3 : 9)),
            child: _buildBlock(context, blocks[i], base, null),
          );
        },
      );
    }
    final children = <Widget>[];
    for (var i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      final isLast = i == blocks.length - 1;
      if (i > 0) {
        final tight = b is _ListItem && blocks[i - 1] is _ListItem;
        children.add(SizedBox(height: tight ? 3 : 9));
      }
      children.add(_buildBlock(context, b, base, isLast ? caretColor : null));
    }
    final lastIsCode = blocks.isNotEmpty && blocks.last is _Code;
    if (caretColor != null && (blocks.isEmpty || lastIsCode)) {
      children.add(Padding(
        padding: EdgeInsets.only(top: blocks.isEmpty ? 0 : 6),
        child: BlinkingCaret(color: caretColor!, height: fontSize * 1.15),
      ));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: children);
  }

  Widget _buildBlock(BuildContext context, _Block b, TextStyle base, Color? caret) {
    final c = context.colors;
    List<InlineSpan> withCaret(List<InlineSpan> spans) => [
          ...spans,
          if (caret != null)
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: BlinkingCaret(color: caret, height: base.fontSize! * 1.1),
            ),
        ];
    switch (b) {
      case _Para(:final text):
        return Text.rich(TextSpan(children: withCaret(_inline(context, text, base))), style: base);
      case _Heading(:final level, :final text):
        final size = switch (level) { 1 => base.fontSize! + 5, 2 => base.fontSize! + 3, _ => base.fontSize! + 1 };
        final style = base.copyWith(fontSize: size, fontWeight: FontWeight.w600, height: 1.4);
        return Text.rich(TextSpan(children: withCaret(_inline(context, text, style))), style: style);
      case _Quote(:final text):
        return Container(
          padding: const EdgeInsets.only(left: 12),
          decoration: BoxDecoration(border: Border(left: BorderSide(color: c.accent.withValues(alpha: 0.6), width: 3))),
          child: Text.rich(
            TextSpan(children: withCaret(_inline(context, text, base))),
            style: base.copyWith(color: c.textSecondary),
          ),
        );
      case _ListItem(:final marker, :final text, :final checked):
        Widget lead;
        if (checked != null) {
          lead = Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Icon(
              checked ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
              size: base.fontSize! + 2,
              color: checked ? c.success : c.textTertiary,
            ),
          );
        } else {
          lead = Text(
            marker,
            style: base.copyWith(color: c.textTertiary, fontWeight: FontWeight.w500),
          );
        }
        return Padding(
          padding: const EdgeInsets.only(left: 2),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: checked != null ? 24 : 20, child: lead),
              Expanded(
                child: Text.rich(
                  TextSpan(children: withCaret(_inline(context, text, base))),
                  style: checked == true ? base.copyWith(color: c.textSecondary) : base,
                ),
              ),
            ],
          ),
        );
      case _Code(:final lang, :final code):
        return _CodeBlock(lang: lang, code: code);
      case _Table(:final header, :final aligns, :final rows):
        return _table(context, header, aligns, rows, base);
    }
  }

  /// GFM 表格：按可用宽度分配列宽、单元格内自动换行（成员的调研结果经常用表格）。
  Widget _table(BuildContext context, List<String> header, List<TextAlign> aligns, List<List<String>> rows, TextStyle base) {
    final c = context.colors;
    final columns = header.length;
    final small = base.copyWith(fontSize: base.fontSize! - 1, height: 1.5);
    Widget cell(String text, int col, {bool head = false}) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Text.rich(
            TextSpan(children: _inline(context, text, head ? small.copyWith(fontWeight: FontWeight.w600) : small)),
            style: head ? small.copyWith(fontWeight: FontWeight.w600) : small,
            textAlign: col < aligns.length ? aligns[col] : TextAlign.start,
          ),
        );
    List<String> fit(List<String> row) =>
        [for (var i = 0; i < columns; i++) i < row.length ? row[i] : ''];
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.paneBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: Table(
        defaultColumnWidth: const FlexColumnWidth(),
        defaultVerticalAlignment: TableCellVerticalAlignment.top,
        border: TableBorder(
          horizontalInside: BorderSide(color: c.divider),
          verticalInside: BorderSide(color: c.divider),
        ),
        children: [
          TableRow(
            decoration: BoxDecoration(color: c.codeBg),
            children: [for (var i = 0; i < columns; i++) cell(header[i], i, head: true)],
          ),
          for (final row in rows)
            TableRow(children: [for (final (i, text) in fit(row).indexed) cell(text, i)]),
        ],
      ),
    );
  }

  List<InlineSpan> _inline(BuildContext context, String text, TextStyle base) {
    final c = context.colors;
    final spans = <InlineSpan>[];
    // 支持：行内代码、加粗、Markdown 链接 [label](<path with spaces>) 或 [label](url/path)、
    // 以及 Codex / 运行时文件引用指令 :codex-file-citation{path="..." purpose="output"}。
    final re = _inlineTokens;
    final host = context.getInheritedWidgetOfExactType<AppScope>()?.notifier?.remote?.base;
    WidgetSpan file(String path, {String label = '', String? line, String? purpose}) => WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: MarkdownFileChip(label: label, destination: path, purpose: purpose,
          lineHint: line ?? fileReferenceLine(path)?.toString()),
    );
    void plain(String value) {
      var offset = 0;
      for (final match in _plainPaths.allMatches(value)) {
        final token = match.group(0)!;
        final path = match.group(1) ?? token.replaceFirst(RegExp(r'[.:]+$'), '');
        if (!looksLikeFileReference(path, delimited: match.group(1) != null) && hostFileLink(path, base: host) == null) {
          // 中文紧贴着路径（“请修改src/sync/retry.py的第3行”）：在词里找出 ASCII 路径。
          if (match.group(1) == null && _cjkChar.hasMatch(token)) {
            for (final m in _embeddedPath.allMatches(token)) {
              final p = m.group(0)!.replaceFirst(RegExp(r'[.:]+$'), '');
              if (!looksLikeFileReference(p)) continue;
              final at = match.start + m.start;
              if (at < offset) continue;
              if (at > offset) spans.add(TextSpan(text: value.substring(offset, at)));
              spans.add(file(p));
              offset = at + p.length;
            }
          }
          continue;
        }
        if (match.start > offset) spans.add(TextSpan(text: value.substring(offset, match.start)));
        spans.add(file(path));
        offset = match.group(1) != null ? match.end : match.start + path.length;
      }
      if (offset < value.length) spans.add(TextSpan(text: value.substring(offset)));
    }
    var last = 0;
    for (final m in re.allMatches(text)) {
      if (m.start > last) plain(text.substring(last, m.start));
      final s = m.group(0)!;
      if (m.group(1) != null) {
        final code = s.substring(1, s.length - 1);
        if (looksLikeFileReference(code, delimited: true) && !RegExp(
            r'^(?:git|python3?|dart|flutter|cd|cat|pytest|npm|node|curl|rg)\s|\s(?:--?|\|)|[;=]',
            caseSensitive: false).hasMatch(code)) {
          spans.add(file(code));
        } else {
          spans.add(TextSpan(
          text: ' ${s.substring(1, s.length - 1)} ',
          style: monoStyle(context, size: base.fontSize! - 1.5, color: c.isDark ? const Color(0xFFE6C9FF) : const Color(0xFF6D28D9))
              .copyWith(backgroundColor: c.isDark ? const Color(0x22B09BFF) : const Color(0x146D28D9), height: base.height),
          ));
        }
      } else if (m.group(2) != null) {
        spans.add(TextSpan(children: _inline(context, s.substring(2, s.length - 2), base),
            style: const TextStyle(fontWeight: FontWeight.w600)));
      } else if (m.group(3) != null) {
        final label = m.group(4)!.trim();
        final dest = (m.group(5) ?? (m.group(6) ?? '').replaceFirst(_linkTitle, '')).trim();
        if (isFileLinkDestination(dest) || hostFileLink(dest, base: host) != null) {
          spans.add(WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
              child: MarkdownFileChip(label: label, destination: dest, lineHint: fileReferenceLine(dest)?.toString()),
            ),
          ));
        } else if (isWebUrlDestination(dest)) {
          spans.add(WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
              child: _WebLinkChip(label: label, url: dest),
            ),
          ));
        } else {
          spans.add(TextSpan(
            text: label,
            style: TextStyle(color: c.accent, decoration: TextDecoration.underline),
          ));
        }
      } else if (m.group(7) != null) {
        final attrs = _parseFileCitationAttrs(m.group(8) ?? '');
        final path = attrs['path'] ?? attrs['file'] ?? attrs['href'] ?? '';
        if (path.isNotEmpty) {
          final label = attrs['label'] ?? attrs['title'] ?? '';
          final purpose = attrs['purpose'];
          final line = attrs['line'] ?? attrs['lines'] ?? attrs['line_start'] ?? attrs['start_line'] ?? attrs['start'];
          spans.add(WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
              child: MarkdownFileChip(label: label, destination: path, purpose: purpose, lineHint: line),
            ),
          ));
        } else {
          spans.add(TextSpan(text: s));
        }
      } else if (m.group(9) != null) {
        spans.add(file(m.group(9)!, line: m.group(10)));
      }
      last = m.end;
    }
    if (last < text.length) plain(text.substring(last));
    return spans;
  }
}

final _inlineTokens = RegExp(
  r'(`[^`\n]+`)|(\*\*[^*\n]+\*\*)|(!?\[([^\]\n]*)\]\((?:<([^>\n]+)>|((?:[^()\n]|\([^()\n]*\))+))\))|(:[\w-]*file-citation\{([^}\n]+)\})|【F:([^†】\n]+)(?:†L(\d+(?:-L?\d+)?))?】',
);
final _linkTitle = RegExp(r'''[\t ]+["'][^"'\n]*["']$''');
final _cjkChar = RegExp(r'[㐀-鿿豈-﫿　-〿＀-￯]');

/// 夹在中文里的 ASCII 路径：可带 ./ 或盘符前缀、多级目录、扩展名，以及 :行号 或 #L行号。
final _embeddedPath = RegExp(
  r'(?<![A-Za-z0-9_./\\-])(?:[A-Za-z]:[\\/]|\.{1,2}/)?[A-Za-z0-9_\-][A-Za-z0-9_.\-]*(?:[\\/][A-Za-z0-9_.\-]+)*'
  r'\.[A-Za-z][A-Za-z0-9]{0,7}(?:#L\d+(?:-L?\d+)?|:\d+(?::\d+)?)?',
);
final _plainPaths = RegExp(
  r'''[A-Za-z][A-Za-z\d+.-]*://[^\s<>、，。；）】]+|["“'‘]([^"'”’\n]+)["”'’]|'''
  r'''(?:[A-Za-z]:[/\\]|[/\\]{2}|/|\.\.?[/\\])[^<>"'‘’“”【】、，。；！？\n\t|]*?\.[A-Za-z][A-Za-z0-9]{0,8}(?:#L\d+(?:-L?\d+)?|:\d+(?::\d+)?)?(?=$|[\s"'’”\])>,;.!?、，。；）】])|'''
  r'''[^\s<>"'‘’“”【】（）、，。；！？(){}\[\]*,;!?：]+''',
);

Map<String, String> _parseFileCitationAttrs(String raw) {
  final out = <String, String>{};
  final re = RegExp(r'''([A-Za-z_][\w-]*)\s*=\s*(?:"([^"\n]*)"|'([^'\n]*)'|([^\s}]+))''');
  for (final m in re.allMatches(raw)) {
    final key = m.group(1)!.toLowerCase();
    final value = (m.group(2) ?? m.group(3) ?? m.group(4) ?? '').trim();
    if (value.isNotEmpty) out[key] = value;
  }
  return out;
}

String? _purposeLabel(String? purpose) {
  if (purpose == null || purpose.trim().isEmpty) return null;
  return switch (purpose.trim().toLowerCase()) {
    'output' => '产出',
    'artifact' => '产物',
    'source' => '源码',
    'input' || 'reference' || 'ref' => '参考',
    _ => purpose.trim(),
  };
}

/// Markdown 中的交互式文件胶囊：带文件类别图标与扩展名徽章，左键预览、右键菜单（预览/下载/打开所在位置/复制路径）。
class MarkdownFileChip extends StatefulWidget {
  const MarkdownFileChip({
    super.key,
    required this.label,
    required this.destination,
    this.purpose,
    this.lineHint,
  });
  final String label;
  final String destination;
  final String? purpose;
  final String? lineHint;

  @override
  State<MarkdownFileChip> createState() => _MarkdownFileChipState();
}

class _MarkdownFileChipState extends State<MarkdownFileChip> {
  bool _hover = false;

  Future<void> _open(BuildContext context, {Offset? menuAt}) async {
    final app = context.getInheritedWidgetOfExactType<AppScope>()?.notifier;
    if (app == null) return;
    final source = context.getInheritedWidgetOfExactType<_FileSource>()?.source;
    final room = source?.room ?? app.roomController;
    final member = source?.memberId;
    final destination = widget.destination;
    final label = widget.label;
    final connection = app.connectionKey;
    String? cwd = source?.cwd;
    var project = source?.projectId;
    final relative = !isAbsoluteFilePath(cleanRawFileDestination(destination)) && hostFileLink(destination, base: app.remote?.base) == null;
    final key = source?.turnKey;
    if (relative && cwd == null && key != null && room != null) {
      final process = room.process(key);
      await process.ensurePanel();
      final recorded = process.panel?.run.workspace;
      cwd = (recorded?['processCwd'] ?? recorded?['configuredCwd']) as String?;
      project = recorded?['projectId'] as String? ?? project;
    }
    if (relative && cwd == null && member != null && room != null && app.roomById(room.roomId)?.memberIds.contains(member) == true) {
      var workspace = app.workspaceOf(room.roomId, member);
      if (workspace == null && (app.capabilities.workspacesBatchVerify || app.isDemo)) {
        try {
          workspace = await room.backend.memberWorkspace(room.roomId, member);
        } on Object {
          // Earlier hosts can still resolve references under the room project.
        }
      }
      project = workspace?.projectId ?? project;
      cwd = workspace?.configuredCwd;
    }
    if (!context.mounted || connection != app.connectionKey || widget.destination != destination) return;
    final ref = resolveFileRef(app, rawPath: destination, label: label, room: room, preferredProjectId: project, cwd: cwd);
    final line = int.tryParse(RegExp(r'\d+').firstMatch(widget.lineHint ?? '')?.group(0) ?? '');
    final page = fileReferencePage(destination);
    final target = PreviewTarget.fromResolved(ref, line: line ?? fileReferenceLine(destination),
        initialPage: page != null && page > 0 ? page - 1 : 0);
    if (menuAt != null) {
      await showFileContextMenu(context, menuAt, ref: ref, target: target);
      return;
    }
    if (target != null) {
      PreviewTarget? fallback;
      if (relative && cwd != null && target.isProjectFile) {
        final rootRef = resolveFileRef(app, rawPath: destination, label: label, room: room, preferredProjectId: target.projectId);
        if (rootRef.hasProjectFile && rootRef.relativePath != target.path) {
          fallback = PreviewTarget.fromResolved(rootRef, line: target.line, initialPage: target.initialPage);
        }
      }
      unawaited(showFilePreviewSheet(context, target, fallback: fallback));
    } else {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        toastBar('无法解析文件预览路径：${ref.rawPath}'),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final cleaned = cleanRawFileDestination(widget.destination);
    final visual = fileVisualOf(cleaned.isNotEmpty ? cleaned : widget.label);
    final tint = visual.color(c.isDark);
    final baseName = cleaned.split(RegExp(r'[\\/]')).where((e) => e.isNotEmpty).lastOrNull ?? cleaned;
    final baseTitle = widget.label.isNotEmpty ? widget.label : baseName;
    final displayTitle = (widget.lineHint != null && widget.lineHint!.isNotEmpty && fileReferenceLine(baseTitle) == null)
        ? '$baseTitle:${widget.lineHint}'
        : baseTitle;
    final purposeText = _purposeLabel(widget.purpose);
    final tipLines = [
      if (purposeText != null) '[$purposeText] $cleaned' else cleaned,
      '点击预览 · 长按或右键查看更多操作',
    ].join('\n');

    return Tooltip(
      message: tipLines,
      waitDuration: const Duration(milliseconds: 450),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _open(context),
          onSecondaryTapDown: (d) => _open(context, menuAt: d.globalPosition),
          onLongPressStart: (d) => _open(context, menuAt: d.globalPosition),
          child: AnimatedContainer(
            duration: Motion.fast,
            constraints: const BoxConstraints(maxWidth: 380),
            padding: const EdgeInsets.fromLTRB(7, 3, 7, 3),
            decoration: BoxDecoration(
              color: _hover
                  ? tint.withValues(alpha: c.isDark ? 0.22 : 0.14)
                  : tint.withValues(alpha: c.isDark ? 0.12 : 0.08),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: tint.withValues(alpha: _hover ? 0.62 : (c.isDark ? 0.32 : 0.28)),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(visual.icon, size: 14.5, color: tint),
                const SizedBox(width: 5),
                Flexible(
                  child: _ChipPath(
                    folder: widget.label.isEmpty ? _folderOf(cleaned) : '',
                    name: displayTitle,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: c.text,
                      height: 1.25,
                    ),
                    folderColor: c.textTertiary,
                  ),
                ),
                if (purposeText != null) ...[
                  const SizedBox(width: 5),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                    decoration: BoxDecoration(
                      color: c.success.withValues(alpha: c.isDark ? 0.2 : 0.14),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      purposeText,
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        color: c.success,
                        height: 1.2,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 5),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                  decoration: BoxDecoration(
                    color: tint.withValues(alpha: c.isDark ? 0.24 : 0.15),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    visual.badge,
                    style: monoStyle(context, size: 9.5, color: tint, weight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 路径里文件名之前的部分（含结尾的分隔符）；只有文件名时为空串。
String _folderOf(String path) {
  final cut = path.lastIndexOf(RegExp(r'[\\/]'));
  if (cut <= 0) return '';
  var folder = path.substring(0, cut + 1);
  if (folder.startsWith('./')) folder = folder.substring(2);
  return folder;
}

/// 文件胶囊里的“目录（淡色，可从中间省略）+ 文件名（完整显示）”。
class _ChipPath extends StatelessWidget {
  const _ChipPath({required this.folder, required this.name, required this.style, required this.folderColor});
  final String folder;
  final String name;
  final TextStyle style;
  final Color folderColor;

  @override
  Widget build(BuildContext context) {
    if (folder.isEmpty) return FitText(name, style: style);
    final folderStyle = style.copyWith(color: folderColor, fontWeight: FontWeight.w400);
    final scaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(builder: (context, box) {
      final p = TextPainter(text: TextSpan(text: name, style: style), maxLines: 1, textDirection: TextDirection.ltr, textScaler: scaler)
        ..layout();
      final nameWidth = p.width;
      p.dispose();
      final room = box.maxWidth - nameWidth;
      final shown = room < 36 ? '' : PathText.fit(folder, folderStyle, room, scaler: scaler);
      return Text.rich(
        TextSpan(children: [
          if (shown.isNotEmpty && shown != '…') TextSpan(text: shown, style: folderStyle),
          TextSpan(text: name),
        ]),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    });
  }
}

class _WebLinkChip extends StatefulWidget {
  const _WebLinkChip({required this.label, required this.url});
  final String label;
  final String url;

  @override
  State<_WebLinkChip> createState() => _WebLinkChipState();
}

class _WebLinkChipState extends State<_WebLinkChip> {
  bool _hover = false;

  void _openUrl(BuildContext context) {
    final uri = Uri.tryParse(widget.url.trim());
    final safeUrl = uri != null &&
            (uri.scheme == 'http' || uri.scheme == 'https') &&
            uri.host.isNotEmpty &&
            !RegExp(r'[\x00-\x1F\x7F]').hasMatch(widget.url)
        ? uri.toString()
        : null;
    if (safeUrl == null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(toastBar('不支持打开此链接格式'));
      return;
    }
    if (Platform.isWindows) {
      // 使用 rundll32 url.dll,FileProtocolHandler 直接交给系统默认浏览器，绕过 cmd.exe 对 &/|/^ 等元字符的解析。
      unawaited(Process.start('rundll32', ['url.dll,FileProtocolHandler', safeUrl], runInShell: false).then(
        (_) {},
        onError: (Object _) {
          Clipboard.setData(ClipboardData(text: safeUrl));
          if (context.mounted) {
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(toastBar('已复制链接：$safeUrl'));
          }
        },
      ));
    } else if (Platform.isAndroid) {
      unawaited(const MethodChannel('agents/window').invokeMethod<bool>('openUrl', {'url': safeUrl}).then(
        (opened) {
          if (opened == true) return;
          Clipboard.setData(ClipboardData(text: safeUrl));
          if (context.mounted) {
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(toastBar('没有可用的浏览器，已复制链接：$safeUrl'));
          }
        },
        onError: (Object _) {
          Clipboard.setData(ClipboardData(text: safeUrl));
          if (context.mounted) {
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(toastBar('已复制链接：$safeUrl'));
          }
        },
      ));
    } else {
      Clipboard.setData(ClipboardData(text: safeUrl));
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(toastBar('已复制链接：$safeUrl'));
    }
  }

  Future<void> _openMenu(BuildContext context, TapDownDetails d) async {
    final c = context.colors;
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final rect = RelativeRect.fromRect(Rect.fromLTWH(d.globalPosition.dx, d.globalPosition.dy, 1, 1), Offset.zero & overlay.size);
    final choice = await showMenu<String>(
      context: context,
      position: rect,
      color: c.paneSolid,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: c.paneBorder)),
      items: const [
        PopupMenuItem(value: 'open', height: 34, child: Text('在浏览器打开', style: TextStyle(fontSize: 12.5))),
        PopupMenuItem(value: 'copy', height: 34, child: Text('复制链接', style: TextStyle(fontSize: 12.5))),
      ],
    );
    if (!context.mounted || choice == null) return;
    if (choice == 'open') {
      _openUrl(context);
    } else if (choice == 'copy') {
      await Clipboard.setData(ClipboardData(text: widget.url));
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(toastBar('已复制链接'));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Tooltip(
      message: widget.url,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _openUrl(context),
          onSecondaryTapDown: (d) => _openMenu(context, d),
          child: Text(
            widget.label,
            style: TextStyle(
              color: c.accent,
              fontWeight: FontWeight.w500,
              decoration: _hover ? TextDecoration.underline : TextDecoration.none,
              decorationColor: c.accent,
            ),
          ),
        ),
      ),
    );
  }
}

class _CodeBlock extends StatelessWidget {
  const _CodeBlock({required this.lang, required this.code});
  final String lang;
  final String code;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.paneBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 6, 0),
            child: Row(
              children: [
                Text(lang.isEmpty ? 'code' : lang, style: monoStyle(context, size: 11, color: c.textTertiary)),
                const Spacer(),
                IconAction(
                  icon: Icons.content_copy_rounded,
                  size: 26,
                  iconSize: 14,
                  tooltip: '复制',
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: code));
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      toastBar('已复制代码', duration: Duration(milliseconds: 1400)),
                    );
                  },
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(14, 2, 14, 12),
            child: Text.rich(TextSpan(children: highlightCode(context, code, language: lang)), style: monoStyle(context, size: 12.5)),
          ),
        ],
      ),
    );
  }
}

/// 语法高亮（按代码块标注的语言；没有标注时用通用规则）。差异视图与消息代码块共用。
List<TextSpan> highlightCode(BuildContext context, String code, {String? language}) =>
    highlightSource(context.colors, code, language: language);

sealed class _Block {
  const _Block();
}

final class _Para extends _Block {
  const _Para(this.text);
  final String text;
}

final class _Heading extends _Block {
  const _Heading(this.level, this.text);
  final int level;
  final String text;
}

final class _Quote extends _Block {
  const _Quote(this.text);
  final String text;
}

final class _ListItem extends _Block {
  const _ListItem({required this.marker, required this.text, this.checked});
  final String marker;
  final String text;
  final bool? checked;
}

final class _Code extends _Block {
  const _Code(this.lang, this.code);
  final String lang;
  final String code;
}

final class _Table extends _Block {
  const _Table(this.header, this.aligns, this.rows);
  final List<String> header;
  final List<TextAlign> aligns;
  final List<List<String>> rows;
}

final _tableDivider = RegExp(r'^\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$');

/// 一行表格拆成单元格：去掉首尾的竖线，`\|` 是单元格里的竖线本身。
List<String> _tableCells(String line) {
  var t = line.trim();
  if (t.startsWith('|')) t = t.substring(1);
  if (t.endsWith('|') && !t.endsWith('\\|')) t = t.substring(0, t.length - 1);
  return [for (final cell in t.replaceAll('\\|', '\u0000').split('|')) cell.replaceAll('\u0000', '|').trim()];
}

TextAlign _tableAlign(String spec) {
  final t = spec.trim();
  if (t.startsWith(':') && t.endsWith(':')) return TextAlign.center;
  if (t.endsWith(':')) return TextAlign.right;
  return TextAlign.start;
}

final _heading = RegExp(r'^(#{1,3})\s+(.*)$');
final _check = RegExp(r'^[-*]\s+\[( |x|X)\]\s+(.*)$');
final _bullet = RegExp(r'^(?:[-*•]\s+|•(?=\[))(.*)$');
final _ordered = RegExp(r'^(\d+)[.)]\s+(.*)$');

/// F2：有界 LRU 块级缓存（容量 200）+ 流式前缀增量解析，避免每个流式 delta 重建全篇语法树。
const _kMaxParseCache = 200;
const _kMaxStreamSnaps = 8;

class _StreamSnap {
  const _StreamSnap(this.prefix, this.closedBlocks);
  final String prefix;
  final List<_Block> closedBlocks;
}

final LinkedHashMap<String, List<_Block>> _parseCache = LinkedHashMap<String, List<_Block>>();
final List<_StreamSnap> _streamSnaps = <_StreamSnap>[];
int _incrementalHits = 0;

@visibleForTesting
int get debugMarkdownCacheSize => _parseCache.length;

@visibleForTesting
int get debugMarkdownIncrementalHits => _incrementalHits;

@visibleForTesting
void debugResetMarkdownCache() {
  _parseCache.clear();
  _streamSnaps.clear();
  _incrementalHits = 0;
}

@visibleForTesting
List<String> debugParseMarkdownSummary(String src) => [
      for (final b in _parse(src))
        switch (b) {
          _Para(:final text) => 'P:$text',
          _Heading(:final level, :final text) => 'H$level:$text',
          _Quote(:final text) => 'Q:$text',
          _ListItem(:final marker, :final text, :final checked) => 'L($marker,$checked):$text',
          _Code(:final lang, :final code) => 'C($lang):$code',
          _Table(:final header, :final rows) => 'T:${header.join('|')}/${rows.length}',
        },
    ];

List<_Block> _parse(String src) {
  final cached = _parseCache.remove(src);
  if (cached != null) {
    _parseCache[src] = cached;
    return cached;
  }

  List<_Block>? baseBlocks;
  var tailSrc = src;
  var prefixOffset = 0;
  for (var i = _streamSnaps.length - 1; i >= 0; i--) {
    final snap = _streamSnaps[i];
    if (snap.prefix.isNotEmpty && src.length > snap.prefix.length && src.startsWith(snap.prefix)) {
      baseBlocks = snap.closedBlocks;
      tailSrc = src.substring(snap.prefix.length);
      prefixOffset = snap.prefix.length;
      _incrementalHits++;
      break;
    }
  }

  final (tailBlocks, tailSafeOffset, tailSafeCount) = _parseRaw(tailSrc);
  final result = baseBlocks == null
      ? List<_Block>.unmodifiable(tailBlocks)
      : List<_Block>.unmodifiable(<_Block>[...baseBlocks, ...tailBlocks]);

  if (_parseCache.length >= _kMaxParseCache) {
    _parseCache.remove(_parseCache.keys.first);
  }
  _parseCache[src] = result;

  final totalSafeOffset = tailSafeOffset > 0 ? prefixOffset + tailSafeOffset : prefixOffset;
  if (totalSafeOffset > 0) {
    final totalSafeCount = (baseBlocks?.length ?? 0) + (tailSafeOffset > 0 ? tailSafeCount : 0);
    final safePrefix = src.substring(0, totalSafeOffset);
    final safeBlocks = List<_Block>.unmodifiable(result.sublist(0, totalSafeCount));
    _streamSnaps.removeWhere((s) => safePrefix.startsWith(s.prefix) || s.prefix == safePrefix);
    _streamSnaps.add(_StreamSnap(safePrefix, safeBlocks));
    if (_streamSnaps.length > _kMaxStreamSnaps) {
      _streamSnaps.removeAt(0);
    }
  }
  return result;
}

(List<_Block> blocks, int safeOffset, int safeBlockCount) _parseRaw(String src) {
  final lines = src.split('\n');
  final out = <_Block>[];
  final para = <String>[];
  void flush() {
    if (para.isNotEmpty) {
      out.add(_Para(para.join('\n')));
      para.clear();
    }
  }

  var safeOffset = 0;
  var safeBlockCount = 0;
  var charPos = 0;
  var i = 0;
  while (i < lines.length) {
    final line = lines[i];
    final lineAdvance = line.length + (i + 1 < lines.length ? 1 : 0);
    final t = line.trimLeft();
    if (t.startsWith('```')) {
      flush();
      final lang = t.substring(3).trim();
      final buf = <String>[];
      charPos += lineAdvance;
      i++;
      while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
        buf.add(lines[i]);
        charPos += lines[i].length + (i + 1 < lines.length ? 1 : 0);
        i++;
      }
      out.add(_Code(lang, buf.join('\n')));
      if (i < lines.length) {
        charPos += lines[i].length + (i + 1 < lines.length ? 1 : 0);
        i++;
      }
      continue;
    }
    if (t.isEmpty) {
      flush();
      charPos += lineAdvance;
      if (i + 1 < lines.length && out.isNotEmpty) {
        safeOffset = charPos;
        safeBlockCount = out.length;
      }
      i++;
      continue;
    }
    if (t.contains('|') && i + 1 < lines.length && _tableDivider.hasMatch(lines[i + 1].trim())) {
      final header = _tableCells(t);
      final divider = _tableCells(lines[i + 1]);
      if (header.length >= 2 && divider.length == header.length) {
        flush();
        charPos += lineAdvance + lines[i + 1].length + (i + 2 < lines.length ? 1 : 0);
        i += 2;
        final rows = <List<String>>[];
        while (i < lines.length && lines[i].trim().contains('|') && lines[i].trim().isNotEmpty) {
          rows.add(_tableCells(lines[i]));
          charPos += lines[i].length + (i + 1 < lines.length ? 1 : 0);
          i++;
        }
        out.add(_Table(header, [for (final d in divider) _tableAlign(d)], rows));
        continue;
      }
    }
    final h = _heading.firstMatch(t);
    if (h != null) {
      flush();
      out.add(_Heading(h.group(1)!.length, h.group(2)!));
    } else if (_check.firstMatch(t) case final m?) {
      flush();
      out.add(_ListItem(marker: '', text: m.group(2)!, checked: m.group(1)!.toLowerCase() == 'x'));
    } else if (_bullet.firstMatch(t) case final m?) {
      flush();
      out.add(_ListItem(marker: '•', text: m.group(1)!));
    } else if (_ordered.firstMatch(t) case final m?) {
      flush();
      out.add(_ListItem(marker: '${m.group(1)}.', text: m.group(2)!));
    } else if (t.startsWith('> ')) {
      flush();
      out.add(_Quote(t.substring(2)));
    } else {
      para.add(line);
    }
    charPos += lineAdvance;
    i++;
  }
  flush();
  return (out, safeOffset, safeBlockCount);
}
