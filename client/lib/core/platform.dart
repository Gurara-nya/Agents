import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

/// 手机（Android / iOS）：触屏、软键盘，主机不在这台设备上。
///
/// 按 [defaultTargetPlatform] 判断，测试里可以用 `debugDefaultTargetPlatformOverride` 模拟手机。
bool get isPhone => defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS;

/// 以触屏为主的平台（手机、平板、折叠屏）：上下拖动属于整页，大面积的背景模糊要省着用。
bool get touchFirst =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS ||
    defaultTargetPlatform == TargetPlatform.fuchsia;

bool get isIOS => defaultTargetPlatform == TargetPlatform.iOS;

/// 实现了设备令牌和文件选择的原生通道 `agents/window`。
bool get hasNativeBridge => !kIsWeb && (Platform.isWindows || Platform.isAndroid || Platform.isIOS);
