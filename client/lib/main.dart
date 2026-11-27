import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'app.dart';

/// 桌面端支持命令行参数：
///   --demo       启动后直接进入演示模式
///   --autoplay   配合 --demo，自动发起一次接力任务，展示流式回复、工具调用和审批
void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
  runApp(AgentsApp(demo: args.contains('--demo'), autoplay: args.contains('--autoplay')));
}
