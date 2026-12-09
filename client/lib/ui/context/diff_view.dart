import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../widgets/common.dart';
import '../widgets/markdown_text.dart';
import '../widgets/segmented_pill.dart';

enum _LineType { meta, hunk, add, del, ctx }

class _Line {
  const _Line(this.type, this.text, this.oldNo, this.newNo);
  final _LineType type;
  final String text;
  final int? oldNo;
  final int? newNo;
}

class _SplitRow {
  const _SplitRow({this.left, this.right, this.hunkHeader});
  final _Line? left;
  final _Line? right;
  final String? hunkHeader;
}

List<_Line> _parse(String diff) {
  final out = <_Line>[];
  var oldNo = 0;
  var newNo = 0;
  var inHunk = false;
  final hunk = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');
  for (final raw in diff.split('\n')) {
    if (raw.startsWith('diff --git ') || raw.startsWith('index ') || raw.startsWith('new file mode ') || raw.startsWith('deleted file mode ')) {
      inHunk = false;
      out.add(_Line(_LineType.meta, raw, null, null));
    } else if (!inHunk && (raw.startsWith('--- ') || raw.startsWith('+++ '))) {
      out.add(_Line(_LineType.meta, raw, null, null));
    } else if (raw.startsWith('@@')) {
      final m = hunk.firstMatch(raw);
      if (m != null) {
        oldNo = int.parse(m.group(1)!);
        newNo = int.parse(m.group(2)!);
      }
      inHunk = true;
      out.add(_Line(_LineType.hunk, raw, null, null));
    } else if (raw.startsWith(r'\ ')) {
      out.add(_Line(_LineType.meta, raw, null, null));
    } else if (inHunk && raw.startsWith('+')) {
      out.add(_Line(_LineType.add, raw.substring(1), null, newNo++));
    } else if (inHunk && raw.startsWith('-')) {
      out.add(_Line(_LineType.del, raw.substring(1), oldNo++, null));
    } else if (!inHunk && (raw.startsWith('---') || raw.startsWith('+++'))) {
      out.add(_Line(_LineType.meta, raw, null, null));
    } else if (raw.startsWith('+')) {
      out.add(_Line(_LineType.add, raw.substring(1), null, newNo++));
    } else if (raw.startsWith('-')) {
      out.add(_Line(_LineType.del, raw.substring(1), oldNo++, null));
    } else {
      final text = raw.startsWith(' ') ? raw.substring(1) : raw;
      out.add(_Line(_LineType.ctx, text, oldNo++, newNo++));
    }
  }
  return out;
}

List<_SplitRow> _toSplitRows(List<_Line> lines) {
  final rows = <_SplitRow>[];
  final pendingDel = <_Line>[];
  final pendingAdd = <_Line>[];
  void flushChanges() {
    final maxLen = pendingDel.length > pendingAdd.length ? pendingDel.length : pendingAdd.length;
    for (var i = 0; i < maxLen; i++) {
      rows.add(_SplitRow(
        left: i < pendingDel.length ? pendingDel[i] : null,
        right: i < pendingAdd.length ? pendingAdd[i] : null,
      ));
    }
    pendingDel.clear();
    pendingAdd.clear();
  }

  for (final l in lines) {
    switch (l.type) {
      case _LineType.meta:
        continue;
      case _LineType.hunk:
        flushChanges();
        rows.add(_SplitRow(hunkHeader: l.text));
      case _LineType.del:
        pendingDel.add(l);
      case _LineType.add:
        pendingAdd.add(l);
      case _LineType.ctx:
        flushChanges();
        rows.add(_SplitRow(left: l, right: l));
    }
  }
  flushChanges();
  return rows;
}

/// F17-FE 差异查看器：支持统一（Unified）/ 并排（Split）切换、改动块（Hunk）上下跳转导航、双行号与语法高亮。
class DiffView extends StatefulWidget {
  const DiffView({super.key, required this.diff, this.initialSplit = false, this.fileName});
  final String diff;
  final bool initialSplit;

  /// 改动的文件名，用于选择语法高亮的语言；不传时从差异头（+++ b/路径）里找。
  final String? fileName;

  @override
  State<DiffView> createState() => _DiffViewState();
}

class _DiffViewState extends State<DiffView> {
  late bool _split = widget.initialSplit;
  late String? _language = _languageOf(widget);

  static String? _languageOf(DiffView w) {
    if (w.fileName != null && w.fileName!.isNotEmpty) return w.fileName;
    final m = RegExp(r'^\+\+\+ (?:b/)?(\S+)', multiLine: true).firstMatch(w.diff);
    return m?.group(1);
  }

  @override
  void didUpdateWidget(covariant DiffView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.diff != widget.diff || oldWidget.fileName != widget.fileName) _language = _languageOf(widget);
  }
  int _activeHunk = 0;
  final Map<int, GlobalKey> _hunkKeys = {};

  void _jumpHunk(int total, int delta) {
    if (total <= 0) return;
    final next = (_activeHunk + delta + total) % total;
    setState(() => _activeHunk = next);
    final ctx = _hunkKeys[next]?.currentContext;
    if (ctx != null && ctx.mounted) {
      Scrollable.ensureVisible(ctx, duration: const Duration(milliseconds: 240), alignment: 0.15);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final lines = _parse(widget.diff).where((l) => l.type != _LineType.meta).toList();
    final hunkIndices = [for (var i = 0; i < lines.length; i++) if (lines[i].type == _LineType.hunk) i];
    final totalHunks = hunkIndices.length;
    final mono = monoStyle(context, size: 12);
    final gutter = monoStyle(context, size: 11, color: c.textTertiary);
    final addBg = c.success.withValues(alpha: c.isDark ? 0.12 : 0.1);
    final delBg = c.danger.withValues(alpha: c.isDark ? 0.12 : 0.09);

    Widget unifiedRow(_Line l, int? hunkOrdinal) {
      final (Color? bg, String sign, Color signColor) = switch (l.type) {
        _LineType.add => (addBg, '+', c.success),
        _LineType.del => (delBg, '−', c.danger),
        _LineType.hunk => (c.accent.withValues(alpha: hunkOrdinal == _activeHunk ? 0.18 : 0.08), '', c.accent),
        _ => (null, ' ', c.textTertiary),
      };
      if (l.type == _LineType.hunk) {
        return Container(
          key: hunkOrdinal == null ? null : _hunkKeys.putIfAbsent(hunkOrdinal, GlobalKey.new),
          color: bg,
          padding: const EdgeInsets.fromLTRB(10, 5, 16, 5),
          child: Text(l.text, softWrap: false, style: mono.copyWith(color: c.accent, fontSize: 11.5)),
        );
      }
      return Container(
        color: bg,
        child: Row(
          children: [
            SizedBox(width: 34, child: Text(l.oldNo?.toString() ?? '', textAlign: TextAlign.right, style: gutter)),
            SizedBox(width: 34, child: Text(l.newNo?.toString() ?? '', textAlign: TextAlign.right, style: gutter)),
            SizedBox(width: 22, child: Text(sign, textAlign: TextAlign.center, style: mono.copyWith(color: signColor))),
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Text.rich(TextSpan(children: highlightCode(context, l.text, language: _language)), softWrap: false, style: mono),
            ),
          ],
        ),
      );
    }

    Widget splitCell(_Line? l, {required bool isRight, required double width}) {
      if (l == null) {
        return Container(
          width: width,
          color: c.isDark ? Colors.white.withValues(alpha: 0.015) : Colors.black.withValues(alpha: 0.015),
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: const Text(' ', style: TextStyle(fontSize: 12)),
        );
      }
      final isChange = isRight ? l.type == _LineType.add : l.type == _LineType.del;
      final bg = isChange ? (isRight ? addBg : delBg) : null;
      final sign = isChange ? (isRight ? '+' : '−') : ' ';
      final signColor = isChange ? (isRight ? c.success : c.danger) : c.textTertiary;
      final numStr = (isRight ? l.newNo : l.oldNo)?.toString() ?? '';
      return Container(
        width: width,
        color: bg,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 32, child: Text(numStr, textAlign: TextAlign.right, style: gutter)),
            SizedBox(width: 18, child: Text(sign, textAlign: TextAlign.center, style: mono.copyWith(color: signColor))),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text.rich(
                  TextSpan(children: highlightCode(context, l.text, language: _language)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: mono,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.paneBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
            decoration: BoxDecoration(
              color: c.isDark ? Colors.white.withValues(alpha: 0.025) : Colors.black.withValues(alpha: 0.02),
              border: Border(bottom: BorderSide(color: c.divider)),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 126,
                  child: SegmentedPill<bool>(
                    values: const [false, true],
                    selected: _split,
                    label: (v) => v ? '并排' : '统一',
                    height: 26,
                    onChanged: (v) => setState(() => _split = v),
                  ),
                ),
                const Spacer(),
                if (totalHunks > 0) ...[
                  Text(
                    '改动块 ${_activeHunk.clamp(0, totalHunks - 1) + 1}/$totalHunks',
                    style: monoStyle(context, size: 11, color: c.textTertiary),
                  ),
                  const SizedBox(width: 4),
                  IconAction(
                    icon: Icons.keyboard_arrow_up_rounded,
                    size: 24,
                    iconSize: 16,
                    tooltip: '上一个改动块',
                    onTap: totalHunks > 1 ? () => _jumpHunk(totalHunks, -1) : null,
                  ),
                  IconAction(
                    icon: Icons.keyboard_arrow_down_rounded,
                    size: 24,
                    iconSize: 16,
                    tooltip: '下一个改动块',
                    onTap: totalHunks > 1 ? () => _jumpHunk(totalHunks, 1) : null,
                  ),
                ],
              ],
            ),
          ),
          LayoutBuilder(
            builder: (context, cons) {
              if (_split) {
                final splitRows = _toSplitRows(lines);
                final totalW = cons.maxWidth < 560 ? 560.0 : cons.maxWidth;
                final halfW = (totalW - 1) / 2;
                var hunkIdx = 0;
                final splitChildren = <Widget>[];
                for (final r in splitRows) {
                  if (r.hunkHeader != null) {
                    final ord = hunkIdx++;
                    splitChildren.add(Container(
                      key: _hunkKeys.putIfAbsent(ord, GlobalKey.new),
                      color: c.accent.withValues(alpha: ord == _activeHunk ? 0.18 : 0.08),
                      padding: const EdgeInsets.fromLTRB(10, 5, 16, 5),
                      child: Text(r.hunkHeader!, style: mono.copyWith(color: c.accent, fontSize: 11.5)),
                    ));
                  } else {
                    splitChildren.add(Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        splitCell(r.left, isRight: false, width: halfW),
                        Container(width: 1, height: 18, color: c.divider),
                        splitCell(r.right, isRight: true, width: halfW),
                      ],
                    ));
                  }
                }
                return SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: totalW,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: splitChildren,
                      ),
                    ),
                  ),
                );
              }
              var hunkIdx = 0;
              return SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: cons.maxWidth),
                  child: IntrinsicWidth(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final l in lines) unifiedRow(l, l.type == _LineType.hunk ? hunkIdx++ : null),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}
