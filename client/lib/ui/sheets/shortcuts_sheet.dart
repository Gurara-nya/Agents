import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import 'sheet.dart';

/// 键盘快捷键一览（Ctrl+/）。补全相关的键位读自设置，改过就显示改后的。
Future<void> showShortcutsSheet(BuildContext context) =>
    showAdaptiveSheet<void>(context, maxWidth: 860, builder: (_) => const ShortcutsSheet());

class ShortcutsSheet extends StatelessWidget {
  const ShortcutsSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final sc = app.settings.autocompleteShortcuts;
    final groups = <(String, IconData, List<(String, String)>)>[
      ('工作区', Icons.dashboard_outlined, [
        ('Ctrl+K', '搜索本圆桌'),
        ('Ctrl+P', '项目文件：搜索、浏览、预览'),
        ('Ctrl+Shift+A', '待处理（审批、提问、决定）'),
        ('Ctrl+1 … 9', '切换到第 1–9 张圆桌'),
        ('Alt+↑ / Alt+↓', '依次只看某位成员的发言'),
        ('Ctrl+B', '收起 / 展开左侧栏'),
        ('Ctrl+Alt+B', '收起 / 展开协作面板'),
        ('Ctrl+,', '设置'),
        ('Ctrl+/', '显示这份快捷键'),
      ]),
      ('输入框', Icons.edit_note_rounded, [
        ('Enter', '发送'),
        ('Shift+Enter', '换行'),
        ('@', '提及成员；没有同名成员时搜索项目文件'),
        ('src/ 或 ./', '按目录补全项目里的文件路径'),
        ('↑ / ↓', '在补全列表里选择'),
        ('Tab / Enter', '采纳选中的路径或成员'),
        (sc.acceptAll.display, '采纳整段行内补全'),
        (sc.acceptWord.display, '采纳一个词'),
        (sc.refreshPredict.display, '重新生成补全'),
        (sc.cycleStyle.display, '切换补全风格'),
        ('Esc', '关闭补全 / 取消引用'),
        ('Ctrl+Shift+V', '粘贴剪贴板截图（Windows）'),
      ]),
      ('文件预览', Icons.description_outlined, [
        ('Ctrl+F', '在文件中查找'),
        ('Enter / Shift+Enter', '下一个 / 上一个匹配'),
        ('Ctrl+G', '跳到指定行'),
        ('Alt+Z', '切换自动换行'),
        ('Esc', '关闭查找或预览'),
      ]),
      ('项目文件（Ctrl+P）', Icons.folder_copy_outlined, [
        ('↑ / ↓', '选择'),
        ('Enter', '预览文件 / 打开文件夹'),
        ('Ctrl+Enter', '把路径插入输入框'),
        ('Backspace', '回到上一级目录（搜索框为空时）'),
      ]),
      ('待处理', Icons.notifications_active_outlined, [
        ('J / K', '上下选择'),
        ('A', '批准 / 允许'),
        ('D', '拒绝'),
        ('Enter', '跳到对应位置'),
      ]),
    ];
    final wide = MediaQuery.sizeOf(context).width >= 720;
    Widget group((String, IconData, List<(String, String)>) g) => Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
          decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(Radii.card)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Icon(g.$2, size: 15, color: c.accent),
              const SizedBox(width: 7),
              Text(g.$1, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
            ]),
            const SizedBox(height: 8),
            for (final (keys, what) in g.$3)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(width: wide ? 140 : 124, child: Wrap(spacing: 4, runSpacing: 4, children: [
                    for (final k in keys.split(' / ')) _Keycap(k),
                  ])),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(what, style: TextStyle(fontSize: 12.5, color: c.textSecondary, height: 1.4)),
                    ),
                  ),
                ]),
              ),
          ]),
        );
    final half = (groups.length / 2).ceil();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 12, 10),
          child: Row(children: [
            Icon(Icons.keyboard_outlined, size: 20, color: c.accent),
            const SizedBox(width: 8),
            Expanded(child: Text('键盘快捷键', style: context.textStyles.titleMedium?.copyWith(fontWeight: FontWeight.w600))),
            IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.maybePop(context)),
          ]),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: wide
                ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Expanded(child: Column(children: [for (final g in groups.take(half)) group(g)])),
                    const SizedBox(width: 12),
                    Expanded(child: Column(children: [for (final g in groups.skip(half)) group(g)])),
                  ])
                : Column(children: [for (final g in groups) group(g)]),
          ),
        ),
      ],
    );
  }
}

class _Keycap extends StatelessWidget {
  const _Keycap(this.label);
  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.07) : Colors.white,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: c.paneBorder),
        boxShadow: [BoxShadow(color: c.shadow.withValues(alpha: 0.18), offset: const Offset(0, 1))],
      ),
      child: Text(label, style: monoStyle(context, size: 11, color: c.text, weight: FontWeight.w500)),
    );
  }
}
