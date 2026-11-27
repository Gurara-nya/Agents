import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../widgets/markdown_text.dart';

enum _LineType { meta, hunk, add, del, ctx }

class _Line {
  const _Line(this.type, this.text, this.oldNo, this.newNo);
  final _LineType type;
  final String text;
  final int? oldNo;
  final int? newNo;
}

List<_Line> _parse(String diff) {
  final out = <_Line>[];
  var oldNo = 0;
  var newNo = 0;
  final hunk = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');
  for (final raw in diff.split('\n')) {
    if (raw.startsWith('---') || raw.startsWith('+++')) {
      out.add(_Line(_LineType.meta, raw, null, null));
    } else if (raw.startsWith('@@')) {
      final m = hunk.firstMatch(raw);
      if (m != null) {
        oldNo = int.parse(m.group(1)!);
        newNo = int.parse(m.group(2)!);
      }
      out.add(_Line(_LineType.hunk, raw, null, null));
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

/// 统一 diff 查看器：双行号、增删底色、语法高亮，长行横向滚动。
class DiffView extends StatelessWidget {
  const DiffView({super.key, required this.diff});
  final String diff;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final lines = _parse(diff).where((l) => l.type != _LineType.meta).toList();
    final mono = monoStyle(context, size: 12);
    final gutter = monoStyle(context, size: 11, color: c.textTertiary);
    final addBg = c.success.withValues(alpha: c.isDark ? 0.12 : 0.1);
    final delBg = c.danger.withValues(alpha: c.isDark ? 0.12 : 0.09);

    Widget row(_Line l) {
      final (Color? bg, String sign, Color signColor) = switch (l.type) {
        _LineType.add => (addBg, '+', c.success),
        _LineType.del => (delBg, '−', c.danger),
        _LineType.hunk => (c.accent.withValues(alpha: 0.08), '', c.accent),
        _ => (null, ' ', c.textTertiary),
      };
      if (l.type == _LineType.hunk) {
        return Container(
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
              child: Text.rich(TextSpan(children: highlightCode(context, l.text)), softWrap: false, style: mono),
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
      child: LayoutBuilder(
        builder: (context, cons) => SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: cons.maxWidth),
            child: IntrinsicWidth(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [for (final l in lines) row(l)],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
