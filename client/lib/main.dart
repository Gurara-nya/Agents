
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'state/settings.dart';
import 'ui/widgets/page_reveal.dart';
import 'ui/windows/app_windows.dart';
import 'core/platform.dart';

/// 桌面端支持命令行参数：
///   --demo       启动后直接进入演示模式
///   --autoplay   配合 --demo，自动发起一次接力任务，展示流式回复、工具调用和审批
///   --theme=light|dark|system  启动时的外观（默认深色）
///   --host=URL   预填主机地址
///   --layout=flow  启动时用流程视图显示聊天
///   --single-window  关闭多窗口（工作过程改用应用内弹层）
void main(List<String> args) {
  enableMultiWindow(args);
  WidgetsFlutterBinding.ensureInitialized();
  if (NativePlatform.isAndroid) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
  final host = args.where((v)=>v.startsWith('--host=')).firstOrNull;
  final settings = AppSettings();
  final theme = switch (args.where((v) => v.startsWith('--theme=')).firstOrNull?.substring(8)) {
    'light' => ThemeMode.light,
    'system' => ThemeMode.system,
    'dark' => ThemeMode.dark,
    _ => settings.themeMode,
  };
  final app = AgentsApp(
    initialSettings: settings,
    host: host?.substring(7),
    demo: args.contains('--demo'),
    autoplay: args.contains('--autoplay'),
    themeMode: theme,
    layout: args.contains('--layout=flow') ? ChatLayout.flow
        : args.contains('--layout=timeline') ? ChatLayout.timeline : settings.chatLayout,
  );
  // 多窗口：主窗口之外，工作过程等页面可以各开一个原生窗口。
  final dark = theme == ThemeMode.dark ||
      (theme == ThemeMode.system && WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark);
  final entry = NativePlatform.isWeb ? app : StartupSurface(dark: dark, child: app);
  if (AppWindows.instance.supported) {
    runWidget(MultiWindowRoot(app: entry));
  } else {
    runApp(entry);
  }
}
