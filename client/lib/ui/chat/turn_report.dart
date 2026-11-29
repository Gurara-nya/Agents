import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../widgets/common.dart';
import '../widgets/markdown_text.dart';

/// 回合小结：成员用 send_message 发了正文后，最终答复里“已发送 / 已完成……”的说明，默认收起。
class TurnReport extends StatefulWidget {
  const TurnReport({super.key, required this.text});
  final String text;

  @override
  State<TurnReport> createState() => _TurnReportState();
}

class _TurnReportState extends State<TurnReport> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final line = widget.text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return Container(
      padding: const EdgeInsets.fromLTRB(9, 6, 6, 6),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.035) : Colors.black.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Pressable(
            onTap: () => setState(() => _open = !_open),
            tooltip: _open ? '收起回合小结' : '展开回合小结',
            child: Row(
              children: [
                Icon(Icons.summarize_outlined, size: 13, color: c.textTertiary),
                const SizedBox(width: 5),
                Text('回合小结', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.textSecondary)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _open ? '' : line,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                  ),
                ),
                Icon(_open ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 16, color: c.textTertiary),
              ],
            ),
          ),
          if (_open) ...[
            const SizedBox(height: 4),
            SelectionArea(child: MarkdownText(widget.text, fontSize: 12.5, color: c.textSecondary)),
          ],
        ],
      ),
    );
  }
}
