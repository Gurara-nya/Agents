import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/theme.dart';
import 'common.dart';

/// 轻量 Markdown：段落、标题、列表、勾选项、引用、行内代码、加粗和带高亮的代码块。
/// 流式输出时传入 [caretColor]，在文字末尾显示闪烁光标。
class MarkdownText extends StatelessWidget {
  const MarkdownText(this.source, {super.key, this.caretColor, this.color, this.fontSize = 14});

  final String source;
  final Color? caretColor;
  final Color? color;
  final double fontSize;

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
        final style = base.copyWith(fontSize: size, fontWeight: FontWeight.w700, height: 1.4);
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
            style: base.copyWith(color: c.textTertiary, fontWeight: FontWeight.w600),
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
    }
  }

  List<InlineSpan> _inline(BuildContext context, String text, TextStyle base) {
    final c = context.colors;
    final spans = <InlineSpan>[];
    final re = RegExp(r'(`[^`\n]+`)|(\*\*[^*\n]+\*\*)');
    var last = 0;
    for (final m in re.allMatches(text)) {
      if (m.start > last) spans.add(TextSpan(text: text.substring(last, m.start)));
      final s = m.group(0)!;
      if (m.group(1) != null) {
        spans.add(TextSpan(
          text: ' ${s.substring(1, s.length - 1)} ',
          style: monoStyle(context, size: base.fontSize! - 1.5, color: c.isDark ? const Color(0xFFE6C9FF) : const Color(0xFF6D28D9))
              .copyWith(backgroundColor: c.isDark ? const Color(0x22B09BFF) : const Color(0x146D28D9), height: base.height),
        ));
      } else {
        spans.add(TextSpan(text: s.substring(2, s.length - 2), style: const TextStyle(fontWeight: FontWeight.w700)));
      }
      last = m.end;
    }
    if (last < text.length) spans.add(TextSpan(text: text.substring(last)));
    return spans;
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
                      const SnackBar(content: Text('已复制代码'), duration: Duration(milliseconds: 1400)),
                    );
                  },
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(14, 2, 14, 12),
            child: Text.rich(TextSpan(children: highlightCode(context, code)), style: monoStyle(context, size: 12.5)),
          ),
        ],
      ),
    );
  }
}

/// 极简语法高亮：注释、字符串、关键字、数字。
List<TextSpan> highlightCode(BuildContext context, String code) {
  final c = context.colors;
  final comment = TextStyle(color: c.textTertiary, fontStyle: FontStyle.italic);
  final string = TextStyle(color: c.isDark ? const Color(0xFF8FE3B0) : const Color(0xFF0A7F4F));
  final keyword = TextStyle(color: c.isDark ? const Color(0xFFC9A7FF) : const Color(0xFF7C3AED), fontWeight: FontWeight.w600);
  final number = TextStyle(color: c.isDark ? const Color(0xFFFFC27A) : const Color(0xFFB45309));
  final re = RegExp(
    r'''(#[^\n]*|//[^\n]*)|("(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*')|\b(def|async|await|return|if|elif|else|is|not|and|or|None|True|False|import|from|class|for|in|while|try|except|raise|with|as|lambda|yield|pass|self|const|final|var|let|function|new|null|true|false)\b|\b(\d+(?:\.\d+)?)\b''',
  );
  final out = <TextSpan>[];
  var last = 0;
  for (final m in re.allMatches(code)) {
    if (m.start > last) out.add(TextSpan(text: code.substring(last, m.start)));
    final style = m.group(1) != null
        ? comment
        : m.group(2) != null
            ? string
            : m.group(3) != null
                ? keyword
                : number;
    out.add(TextSpan(text: m.group(0), style: style));
    last = m.end;
  }
  if (last < code.length) out.add(TextSpan(text: code.substring(last)));
  return out;
}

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

final _heading = RegExp(r'^(#{1,3})\s+(.*)$');
final _check = RegExp(r'^[-*]\s+\[( |x|X)\]\s+(.*)$');
final _bullet = RegExp(r'^[-*•]\s+(.*)$');
final _ordered = RegExp(r'^(\d+)[.)]\s+(.*)$');

List<_Block> _parse(String src) {
  final lines = src.split('\n');
  final out = <_Block>[];
  final para = <String>[];
  void flush() {
    if (para.isNotEmpty) {
      out.add(_Para(para.join('\n')));
      para.clear();
    }
  }

  var i = 0;
  while (i < lines.length) {
    final line = lines[i];
    final t = line.trimLeft();
    if (t.startsWith('```')) {
      flush();
      final lang = t.substring(3).trim();
      final buf = <String>[];
      i++;
      while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
        buf.add(lines[i]);
        i++;
      }
      out.add(_Code(lang, buf.join('\n')));
      i++;
      continue;
    }
    if (t.isEmpty) {
      flush();
      i++;
      continue;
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
    i++;
  }
  flush();
  return out;
}
