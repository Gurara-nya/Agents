import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/syntax.dart';
import '../../core/theme.dart';
import 'common.dart';

/// 文件预览里的源码 / 文本查看器：行号、语法高亮、引用行高亮、查找（Ctrl+F）、跳到行（Ctrl+G）、
/// 自动换行切换（Alt+Z）。不换行时每行等高，跳转精确；换行时按估算滚动。
class CodeViewer extends StatefulWidget {
  const CodeViewer({
    super.key,
    required this.text,
    required this.fileName,
    this.startLine = 1,
    this.citedLine,
    this.footer,
    this.wrapByDefault,
    this.languageLabel,
  });

  final String text;
  final String fileName;

  /// 第一行的行号（分段加载时不是 1）。
  final int startLine;

  /// 引用的行（高亮并滚到这里）。
  final int? citedLine;
  final Widget? footer;

  /// 默认是否自动换行；null 时源码不换行、纯文本换行。
  final bool? wrapByDefault;
  final String? languageLabel;

  @override
  State<CodeViewer> createState() => CodeViewerState();
}

class CodeViewerState extends State<CodeViewer> {
  static const _fontSize = 12.5;
  static const _lineHeight = 1.6;
  static double get _rowHeight => _fontSize * _lineHeight;

  final _focus = FocusNode(debugLabel: 'code-viewer');
  final _scroll = ScrollController();
  final _hScroll = ScrollController();
  final _find = TextEditingController();
  final _findFocus = FocusNode(debugLabel: 'code-find');

  late List<String> _lines;
  late List<List<TokSpan>> _toks;
  late SyntaxSpec? _spec;
  late bool _wrap;
  bool _finding = false;
  bool _caseSensitive = false;
  List<(int line, int start, int end)> _matches = const [];
  int _current = -1;
  int? _flash;
  Timer? _flashTimer;
  double _charWidth = 7.5;
  int _maxCols = 80;

  @override
  void initState() {
    super.initState();
    _spec = syntaxFor(widget.fileName);
    _wrap = widget.wrapByDefault ?? _spec == null;
    _prepare();
    _find.addListener(_search);
    if (widget.citedLine != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _jumpTo(widget.citedLine!, flash: true));
    }
  }

  @override
  void didUpdateWidget(covariant CodeViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text || oldWidget.fileName != widget.fileName) {
      _spec = syntaxFor(widget.fileName);
      _prepare();
      _search();
    }
  }

  @override
  void dispose() {
    _flashTimer?.cancel();
    _focus.dispose();
    _scroll.dispose();
    _hScroll.dispose();
    _find.dispose();
    _findFocus.dispose();
    super.dispose();
  }

  void _prepare() {
    final raw = widget.text.split('\n');
    if (raw.length > 1 && raw.last.isEmpty) raw.removeLast();
    _lines = [
      for (final l in raw) (l.endsWith('\r') ? l.substring(0, l.length - 1) : l).replaceAll('\t', '    '),
    ];
    final spec = _spec;
    if (spec == null) {
      _toks = List.filled(_lines.length, const <TokSpan>[]);
    } else {
      final h = LineHighlighter(spec);
      _toks = [for (final l in _lines) l.length > 4000 ? const <TokSpan>[] : h.line(l)];
    }
    var cols = 1;
    for (final l in _lines) {
      var w = 0;
      for (final r in l.runes) {
        w += r > 0x2E80 ? 2 : 1;
      }
      if (w > cols) cols = w;
    }
    _maxCols = math.min(cols, 2000);
  }

  int get lineCount => _lines.length;

  void openFind() {
    setState(() => _finding = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _findFocus.requestFocus();
      _find.selection = TextSelection(baseOffset: 0, extentOffset: _find.text.length);
    });
  }

  void _closeFind() {
    setState(() {
      _finding = false;
      _matches = const [];
      _current = -1;
    });
    _focus.requestFocus();
  }

  void _search() {
    final q = _find.text;
    if (q.isEmpty) {
      setState(() {
        _matches = const [];
        _current = -1;
      });
      return;
    }
    final needle = _caseSensitive ? q : q.toLowerCase();
    final found = <(int, int, int)>[];
    for (var i = 0; i < _lines.length && found.length < 5000; i++) {
      final hay = _caseSensitive ? _lines[i] : _lines[i].toLowerCase();
      var at = hay.indexOf(needle);
      while (at >= 0 && found.length < 5000) {
        found.add((i, at, at + needle.length));
        at = hay.indexOf(needle, at + math.max(1, needle.length));
      }
    }
    setState(() {
      _matches = found;
      _current = found.isEmpty ? -1 : 0;
    });
    if (found.isNotEmpty) _scrollToIndex(found.first.$1);
  }

  void _step(int delta) {
    if (_matches.isEmpty) return;
    setState(() => _current = (_current + delta + _matches.length) % _matches.length);
    _scrollToIndex(_matches[_current].$1);
  }

  Future<void> goToLine() async {
    final first = widget.startLine;
    final last = widget.startLine + _lines.length - 1;
    final chosen = await showDialog<int>(
      context: context,
      builder: (ctx) {
        int? number;
        return StatefulBuilder(
          builder: (ctx, update) {
            final ok = number != null && number! >= first && number! <= last;
            return AlertDialog(
              title: const Text('跳到行'),
              content: TextField(
                autofocus: true,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(hintText: '$first – $last'),
                onChanged: (s) => update(() => number = int.tryParse(s)),
                onSubmitted: (_) {
                  if (ok) Navigator.pop(ctx, number);
                },
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
                TextButton(onPressed: ok ? () => Navigator.pop(ctx, number) : null, child: const Text('跳转')),
              ],
            );
          },
        );
      },
    );
    if (mounted && chosen != null) _jumpTo(chosen, flash: true);
    _focus.requestFocus();
  }

  void toggleWrap() => setState(() => _wrap = !_wrap);

  void _jumpTo(int lineNumber, {bool flash = false}) {
    final index = lineNumber - widget.startLine;
    if (index < 0 || index >= _lines.length) return;
    _scrollToIndex(index, center: true);
    if (flash) {
      _flashTimer?.cancel();
      setState(() => _flash = index);
      _flashTimer = Timer(const Duration(milliseconds: 1600), () {
        if (mounted) setState(() => _flash = null);
      });
    }
  }

  void _scrollToIndex(int index, {bool center = true}) {
    if (!_scroll.hasClients) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToIndex(index, center: center));
      return;
    }
    final position = _scroll.position;
    double offset;
    if (_wrap) {
      // 换行后行高不一：按字符数粗估每行占几行。
      final width = math.max(120.0, position.viewportDimension > 0 ? (context.size?.width ?? 600) - 80 : 600);
      final perRow = math.max(20, (width / _charWidth).floor());
      var rows = 0;
      for (var i = 0; i < index && i < _lines.length; i++) {
        rows += math.max(1, (_lines[i].length / perRow).ceil());
      }
      offset = rows * _rowHeight;
    } else {
      offset = index * _rowHeight;
    }
    if (center) offset -= position.viewportDimension / 3;
    final target = offset.clamp(0.0, position.maxScrollExtent);
    final current = position.pixels;
    if (target < current || target > current + position.viewportDimension - _rowHeight * 2 || center) {
      _scroll.animateTo(target, duration: Motion.medium, curve: Motion.emphasized);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final ctrl = HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;
    final key = e.logicalKey;
    if (ctrl && key == LogicalKeyboardKey.keyF) {
      openFind();
      return KeyEventResult.handled;
    }
    if (ctrl && key == LogicalKeyboardKey.keyG) {
      unawaited(goToLine());
      return KeyEventResult.handled;
    }
    if (HardwareKeyboard.instance.isAltPressed && key == LogicalKeyboardKey.keyZ) {
      toggleWrap();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f3) {
      _step(HardwareKeyboard.instance.isShiftPressed ? -1 : 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && _finding) {
      _closeFind();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _onFindKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    if (e.logicalKey == LogicalKeyboardKey.enter || e.logicalKey == LogicalKeyboardKey.numpadEnter) {
      _step(HardwareKeyboard.instance.isShiftPressed ? -1 : 1);
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.escape) {
      _closeFind();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final mono = monoStyle(context, size: _fontSize, color: c.text).copyWith(height: _lineHeight);
    final probe = TextPainter(text: TextSpan(text: 'MMMMMMMMMM', style: mono), textDirection: TextDirection.ltr)..layout();
    _charWidth = probe.width / 10;
    probe.dispose();
    final last = widget.startLine + _lines.length - 1;
    final gutter = 14.0 + _charWidth * '$last'.length;
    final palette = SyntaxPalette(c);
    final matchesByLine = <int, List<(int, int, bool)>>{};
    for (var i = 0; i < _matches.length; i++) {
      final m = _matches[i];
      (matchesByLine[m.$1] ??= []).add((m.$2, m.$3, i == _current));
    }
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Toolbar(
            language: widget.languageLabel ?? _spec?.id,
            lines: _lines.length,
            startLine: widget.startLine,
            wrap: _wrap,
            finding: _finding,
            onFind: openFind,
            onGoTo: goToLine,
            onWrap: toggleWrap,
          ),
          AnimatedSize(
            duration: Motion.fast,
            alignment: Alignment.topCenter,
            child: !_finding
                ? const SizedBox(width: double.infinity)
                : _FindBar(
                    controller: _find,
                    focusNode: _findFocus,
                    onKey: _onFindKey,
                    count: _matches.length,
                    current: _current,
                    caseSensitive: _caseSensitive,
                    onCase: () {
                      setState(() => _caseSensitive = !_caseSensitive);
                      _search();
                    },
                    onPrev: () => _step(-1),
                    onNext: () => _step(1),
                    onClose: _closeFind,
                  ),
          ),
          Expanded(
            child: Container(
              margin: EdgeInsets.fromLTRB(14, 6, 14, widget.footer == null ? 14 : 8),
              decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(12)),
              clipBehavior: Clip.antiAlias,
              child: LayoutBuilder(builder: (context, box) {
                final contentWidth = math.max(box.maxWidth, gutter + 26 + _charWidth * (_maxCols + 2));
                Widget row(BuildContext context, int i) {
                  final number = widget.startLine + i;
                  final cited = number == widget.citedLine;
                  final flash = i == _flash;
                  final spans = _withMatches(
                    _lines[i],
                    spansForLine(_lines[i], _toks[i], palette),
                    matchesByLine[i],
                    c,
                  );
                  final band = flash
                      ? c.accent.withValues(alpha: 0.22)
                      : cited
                          ? c.accent.withValues(alpha: c.isDark ? 0.14 : 0.1)
                          : null;
                  return Container(
                    color: band,
                    padding: const EdgeInsets.only(right: 12),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      SelectionContainer.disabled(
                        child: Container(
                          width: gutter,
                          padding: const EdgeInsets.only(right: 10),
                          decoration: BoxDecoration(
                            border: cited ? Border(left: BorderSide(color: c.accent, width: 2.5)) : null,
                          ),
                          child: Text('$number',
                              textAlign: TextAlign.end,
                              style: mono.copyWith(color: cited ? c.accent : c.textTertiary, fontSize: _fontSize - 1)),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text.rich(
                          TextSpan(children: spans),
                          style: mono,
                          softWrap: _wrap,
                          overflow: _wrap ? null : TextOverflow.visible,
                        ),
                      ),
                    ]),
                  );
                }

                final list = ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  itemExtent: _wrap ? null : _rowHeight,
                  itemCount: _lines.length,
                  itemBuilder: row,
                );
                final selectable = SelectionArea(child: list);
                if (_wrap) return Scrollbar(controller: _scroll, child: selectable);
                return Scrollbar(
                  controller: _hScroll,
                  notificationPredicate: (n) => n.depth == 0,
                  child: SingleChildScrollView(
                    controller: _hScroll,
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: contentWidth,
                      height: box.maxHeight,
                      child: Scrollbar(controller: _scroll, child: selectable),
                    ),
                  ),
                );
              }),
            ),
          ),
          if (widget.footer != null) Padding(padding: const EdgeInsets.fromLTRB(14, 0, 14, 12), child: widget.footer),
        ],
      ),
    );
  }

  /// 在已高亮的片段上叠加查找结果的底色。
  List<InlineSpan> _withMatches(String text, List<TextSpan> spans, List<(int, int, bool)>? hits, AppColors c) {
    if (hits == null || hits.isEmpty) return spans;
    final out = <InlineSpan>[];
    var pos = 0;
    for (final span in spans) {
      final t = span.text ?? '';
      final start = pos;
      final end = pos + t.length;
      var cursor = start;
      for (final (a, b, current) in hits) {
        if (b <= cursor || a >= end) continue;
        final s = math.max(a, cursor);
        final e = math.min(b, end);
        if (s > cursor) out.add(TextSpan(text: text.substring(cursor, s), style: span.style));
        out.add(TextSpan(
          text: text.substring(s, e),
          style: (span.style ?? const TextStyle()).copyWith(
            backgroundColor: current
                ? const Color(0xFFFF9F0A).withValues(alpha: 0.75)
                : const Color(0xFFFFD60A).withValues(alpha: c.isDark ? 0.28 : 0.45),
            color: current ? Colors.black : null,
          ),
        ));
        cursor = e;
      }
      if (cursor < end) out.add(TextSpan(text: text.substring(cursor, end), style: span.style));
      pos = end;
    }
    return out;
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar({
    required this.language,
    required this.lines,
    required this.startLine,
    required this.wrap,
    required this.finding,
    required this.onFind,
    required this.onGoTo,
    required this.onWrap,
  });

  final String? language;
  final int lines;
  final int startLine;
  final bool wrap;
  final bool finding;
  final VoidCallback onFind;
  final VoidCallback onGoTo;
  final VoidCallback onWrap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final range = startLine > 1 ? '第 $startLine–${startLine + lines - 1} 行' : '$lines 行';
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 8, 14, 0),
      child: Row(children: [
        if (language != null) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
            decoration: BoxDecoration(color: c.hover, borderRadius: BorderRadius.circular(5)),
            child: Text(_languageName(language!), style: monoStyle(context, size: 10.5, color: c.textSecondary)),
          ),
          const SizedBox(width: 8),
        ],
        Text(range, style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
        const Spacer(),
        IconAction(
          icon: Icons.search_rounded,
          size: 28,
          iconSize: 16,
          active: finding,
          tooltip: '在文件中查找（Ctrl+F）',
          onTap: onFind,
        ),
        IconAction(icon: Icons.low_priority_rounded, size: 28, iconSize: 16, tooltip: '跳到行（Ctrl+G）', onTap: onGoTo),
        IconAction(
          icon: Icons.wrap_text_rounded,
          size: 28,
          iconSize: 16,
          active: wrap,
          tooltip: wrap ? '关闭自动换行（Alt+Z）' : '自动换行（Alt+Z）',
          onTap: onWrap,
        ),
      ]),
    );
  }

  static String _languageName(String id) => switch (id) {
        'python' => 'Python',
        'dart' => 'Dart',
        'js' => 'JS / TS',
        'c' => 'C 系',
        'shell' => 'Shell',
        'powershell' => 'PowerShell',
        'sql' => 'SQL',
        'json' => 'JSON',
        'yaml' => 'YAML',
        'toml' => 'TOML / INI',
        'css' => 'CSS',
        'markup' => 'HTML / XML',
        'markdown' => 'Markdown',
        'diff' => 'Diff',
        _ => id,
      };
}

class _FindBar extends StatelessWidget {
  const _FindBar({
    required this.controller,
    required this.focusNode,
    required this.onKey,
    required this.count,
    required this.current,
    required this.caseSensitive,
    required this.onCase,
    required this.onPrev,
    required this.onNext,
    required this.onClose,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final FocusOnKeyEventCallback onKey;
  final int count;
  final int current;
  final bool caseSensitive;
  final VoidCallback onCase;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = controller.text.isEmpty ? '' : (count == 0 ? '无结果' : '${current + 1} / ${count >= 5000 ? '5000+' : count}');
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 0),
      child: Container(
        height: 36,
        padding: const EdgeInsets.only(left: 10, right: 4),
        decoration: BoxDecoration(
          color: c.isDark ? Colors.black.withValues(alpha: 0.25) : Colors.white.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: count == 0 && controller.text.isNotEmpty ? c.danger.withValues(alpha: 0.6) : c.paneBorder),
        ),
        child: Row(children: [
          Icon(Icons.search_rounded, size: 15, color: c.textTertiary),
          const SizedBox(width: 6),
          Expanded(
            child: Focus(
              onKeyEvent: onKey,
              child: TextField(
                controller: controller,
                focusNode: focusNode,
                style: TextStyle(fontSize: 13, color: c.text),
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  hintText: '查找（Enter 下一个，Shift+Enter 上一个）',
                  hintStyle: TextStyle(fontSize: 12.5, color: c.textTertiary),
                ),
              ),
            ),
          ),
          Text(status, style: TextStyle(fontSize: 11.5, color: count == 0 ? c.danger : c.textSecondary)),
          const SizedBox(width: 4),
          IconAction(
            icon: Icons.text_fields_rounded,
            size: 26,
            iconSize: 15,
            active: caseSensitive,
            tooltip: caseSensitive ? '区分大小写（已开）' : '区分大小写',
            onTap: onCase,
          ),
          IconAction(icon: Icons.keyboard_arrow_up_rounded, size: 26, iconSize: 17, tooltip: '上一个（Shift+Enter）', onTap: count > 0 ? onPrev : null),
          IconAction(icon: Icons.keyboard_arrow_down_rounded, size: 26, iconSize: 17, tooltip: '下一个（Enter）', onTap: count > 0 ? onNext : null),
          IconAction(icon: Icons.close_rounded, size: 26, iconSize: 15, tooltip: '关闭查找（Esc）', onTap: onClose),
        ]),
      ),
    );
  }
}
