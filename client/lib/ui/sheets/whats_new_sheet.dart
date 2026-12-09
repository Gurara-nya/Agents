import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../core/version.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/orbit_logo.dart';
import 'file_finder_sheet.dart';
import 'sheet.dart';
import 'shortcuts_sheet.dart';

/// 本版的新功能（升级后第一次进入工作区时自动展示一次，也可以从设置里打开）。
const whatsNew = <(IconData, String, String)>[
  (Icons.route_rounded, '输入路径自动补全', '在输入框里打 src/、./ 或 lib\\，按目录列出项目里的文件和文件夹；@ 加文件名在整个项目里模糊搜索。↑↓ 选择，Tab 补全。'),
  (Icons.folder_copy_outlined, '项目文件：快速打开与浏览', 'Ctrl+P 搜索或逐级浏览项目文件，显示最近修改；Enter 预览，Ctrl+Enter 把路径插入输入框。'),
  (Icons.code_rounded, '更好的文件预览', '源码按语言高亮，Ctrl+F 查找、Ctrl+G 跳到行、Alt+Z 切换自动换行；引用的行自动定位并高亮。消息里的代码块和差异视图也按语言着色。'),
  (Icons.link_rounded, '更准的文件识别', '回复里紧贴中文的路径（“修改src/a.py的第3行”）也能点开；文件胶囊显示所在目录；Node.js 这类名词不再误认成文件。'),
  (Icons.short_text_rounded, '不再悄悄截断', '名称、路径、状态放不下时可以悬停（手机上长按）看全文；路径从中间省略，始终保留文件名；窄屏下卡片和状态行自动换行。'),
  (Icons.notifications_none_rounded, '统一的操作反馈', '所有提示条使用同一种样式，按成功、提醒、失败着色；宽屏上不再横跨整个窗口。'),
  (Icons.keyboard_outlined, '键盘优先', 'Ctrl+/ 查看全部快捷键，Ctrl+, 打开设置；刚进入工作区或关掉弹层后快捷键立即可用。'),
];

Future<void> showWhatsNewSheet(BuildContext context) =>
    showAdaptiveSheet<void>(context, maxWidth: 620, builder: (_) => const WhatsNewSheet());

/// 升级后第一次进入工作区：展示一次新功能并记下版本。全新安装只记版本，不打扰。
void maybeShowWhatsNew(BuildContext context) {
  final app = AppScope.read(context);
  final s = app.settings;
  if (!s.persistent || s.lastSeenVersion == kClientVersion) return;
  final upgraded = s.hadPrefs;
  s.update((x) => x.lastSeenVersion = kClientVersion);
  if (!upgraded) return;
  unawaited(showWhatsNewSheet(context));
}

class WhatsNewSheet extends StatelessWidget {
  const WhatsNewSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 12, 6),
          child: Row(children: [
            const OrbitLogo(size: 30),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Agents $kClientVersion 新功能', style: context.textStyles.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text('文件补全、快速打开、预览与整体界面的打磨', style: TextStyle(fontSize: 12, color: c.textSecondary)),
              ]),
            ),
            IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.maybePop(context)),
          ]),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Column(children: [
              for (final (icon, title, body) in whatsNew)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.fromLTRB(12, 11, 14, 11),
                  decoration: BoxDecoration(color: c.card, borderRadius: BorderRadius.circular(Radii.card)),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(color: c.accentSoft, borderRadius: BorderRadius.circular(9)),
                      child: Icon(icon, size: 17, color: c.accent),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(title, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text)),
                        const SizedBox(height: 3),
                        Text(body, style: TextStyle(fontSize: 12.5, height: 1.5, color: c.textSecondary)),
                      ]),
                    ),
                  ]),
                ),
            ]),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton.icon(
                onPressed: () {
                  // 弹层关闭后它自己的 context 就失效了：在导航器的 overlay 上打开下一个。
                  final host = Navigator.of(context).overlay?.context;
                  Navigator.maybePop(context);
                  if (host != null) unawaited(showShortcutsSheet(host));
                },
                icon: const Icon(Icons.keyboard_outlined, size: 16),
                label: const Text('查看快捷键'),
              ),
              if (AppScope.read(context).connected)
                OutlinedButton.icon(
                  onPressed: () {
                    final host = Navigator.of(context).overlay?.context;
                    Navigator.maybePop(context);
                    if (host != null) unawaited(showFileFinder(host));
                  },
                  icon: const Icon(Icons.folder_copy_outlined, size: 16),
                  label: const Text('试试项目文件'),
                ),
              FilledButton(onPressed: () => Navigator.maybePop(context), child: const Text('开始使用')),
            ],
          ),
        ),
      ],
    );
  }
}
