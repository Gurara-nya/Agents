import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// 本机偏好。目前只保存在内存里。
/// TODO: 普通偏好用 shared_preferences 持久化，设备令牌放进系统安全存储。
class AppSettings extends ChangeNotifier {
  AppSettings()
      : glass = !Platform.isAndroid,
        deviceName = _defaultDeviceName();

  ThemeMode themeMode = ThemeMode.dark;
  bool reduceMotion = false;

  /// 毛玻璃（背景模糊）。安卓默认关闭以省电。
  bool glass;
  String serverUrl = '';
  String deviceName;

  void update(void Function(AppSettings s) change) {
    change(this);
    notifyListeners();
  }

  static String _defaultDeviceName() {
    final os = switch (defaultTargetPlatform) {
      TargetPlatform.windows => 'Windows',
      TargetPlatform.macOS => 'Mac',
      TargetPlatform.android => 'Android',
      TargetPlatform.iOS => 'iPhone',
      _ => 'Linux',
    };
    try {
      final host = Platform.localHostname;
      if (host.isNotEmpty) return '$host · $os';
    } on Object {
      // 部分平台拿不到主机名
    }
    return '我的 $os';
  }
}
