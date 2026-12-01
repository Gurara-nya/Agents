import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 系统通知被点开或点了通知上的按钮。
@immutable
class NotificationEvent {
  const NotificationEvent({required this.tag, this.roomId, this.kind, this.targetId, this.optionId});

  /// 通知的标识（`approval:ID` / `question:ID` / `done:圆桌ID` …）。
  final String tag;
  final String? roomId;

  /// approval | question | done | error | open
  final String? kind;

  /// 审批 / 提问的 ID。
  final String? targetId;

  /// 点的是通知上的按钮（审批选项）时，选项 ID；点通知本身时为 null。
  final String? optionId;

  static NotificationEvent? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final tag = raw['tag'];
    if (tag is! String || tag.isEmpty) return null;
    String? s(String k) => raw[k] is String && (raw[k] as String).isNotEmpty ? raw[k] as String : null;
    return NotificationEvent(tag: tag, roomId: s('roomId'), kind: s('kind'), targetId: s('targetId'), optionId: s('optionId'));
  }
}

/// 通知上的一个按钮（审批选项）。
@immutable
class NotificationAction {
  const NotificationAction(this.id, this.label);
  final String id;
  final String label;
}

/// 原生壳的系统集成（通道 `agents/window`）：系统通知、后台保持连接、画中画悬浮窗。
///
/// Android（MainActivity.kt）实现全部；Windows（flutter_window.cpp）实现托盘通知；
/// 其余平台和测试里没有实现，调用静默失败。
class SystemBridge {
  SystemBridge._();

  /// 测试里替换原生调用（覆盖 show / cancel 等方法）。
  @visibleForTesting
  SystemBridge.test();

  static final instance = SystemBridge._();

  /// 测试里模拟“点开通知 / 点了通知按钮”。
  @visibleForTesting
  void emit(NotificationEvent e) => _events.add(e);

  static const _channel = MethodChannel('agents/window');

  /// 正处于画中画（悬浮小窗）中。
  final pipMode = ValueNotifier<bool>(false);

  final _events = StreamController<NotificationEvent>.broadcast();

  /// 通知被点开、通知按钮被点。
  Stream<NotificationEvent> get events => _events.stream;

  bool _installed = false;

  void install() {
    if (_installed) return;
    _installed = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'notificationTap':
        case 'notificationAction':
          final e = NotificationEvent.fromMap(call.arguments);
          if (e != null) _events.add(e);
        case 'pipChanged':
          pipMode.value = call.arguments == true;
      }
      return null;
    });
  }

  Future<T?> _call<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      debugPrint('agents/window $method: ${e.message}');
      return null;
    }
  }

  /// 系统允许本应用发通知（Android 13+ 需要运行时授权；用户也可能在系统设置里关掉）。
  Future<bool> notificationsAllowed() async => await _call<bool>('notificationsAllowed') ?? false;

  /// 请求通知权限（Android 13+ 弹系统对话框），返回是否已允许。
  Future<bool> requestNotificationPermission() async => await _call<bool>('requestNotificationPermission') ?? false;

  /// 打开本应用的系统通知设置页（用户拒绝过两次后系统不再弹授权框）。
  Future<bool> openNotificationSettings() async => await _call<bool>('openNotificationSettings') ?? false;

  /// 发一条系统通知。[channel]：attention（需要你处理）/ updates（成员进度）。
  Future<void> show({
    required String tag,
    required String title,
    required String body,
    String channel = 'attention',
    String? roomId,
    String? kind,
    String? targetId,
    String? subtext,
    List<NotificationAction> actions = const [],
  }) =>
      _call<void>('showNotification', {
        'tag': tag,
        'title': title,
        'body': body,
        'channel': channel,
        'roomId': roomId,
        'kind': kind,
        'targetId': targetId,
        'subtext': subtext,
        'actions': [for (final a in actions) {'id': a.id, 'label': a.label}],
      });

  Future<void> cancel(String tag) => _call<void>('cancelNotification', {'tag': tag});

  Future<void> cancelAll() => _call<void>('cancelAllNotifications');

  /// Android：应用离开前台时启动前台服务保持与主机的连接（常驻通知显示 [text]），回到前台时停止。
  Future<void> setKeepAlive(bool enabled, {String text = ''}) =>
      _call<void>('setKeepAlive', {'enabled': enabled, 'text': text});

  /// Android：离开应用时自动缩成画中画悬浮窗（显示成员进度）。
  Future<void> setPip(bool enabled) => _call<void>('setPip', {'enabled': enabled});

  /// Android：现在就缩成画中画悬浮窗。
  Future<bool> enterPip() async => await _call<bool>('enterPip') ?? false;

  /// 应用是被点通知启动的：取出那条通知（只取一次）。
  Future<NotificationEvent?> takeLaunchNotification() async =>
      NotificationEvent.fromMap(await _call<Object?>('takeLaunchNotification'));
}
