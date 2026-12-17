import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../data/autocomplete_models.dart';
import 'connections.dart';
import 'prefs_store.dart';
import '../core/platform.dart';

export 'connections.dart' show SavedConnection;

/// Keep the orchestration screens available for development while they are redesigned.
const orchestratorUiEnabled = bool.fromEnvironment('AGENTS_ORCHESTRATOR_UI');

/// 聊天区域的显示方式：对话时间线 / 流程视图 / 指挥台（0.9 核心全画布工作台）。
enum ChatLayout { timeline, flow, orchestrator }

/// 本机前端偏好（纯 UI 外观、动效、快捷键与最近主机；后端服务配置由后端托管）。
/// F4：通过 [PrefsStore] 原子持久化到本机用户目录，重启后自动恢复。
/// Windows 设备令牌由 RemoteBackend 保存在系统凭据管理器。
class AppSettings extends ChangeNotifier {
  AppSettings({PrefsStore? store})
      : _store = store ?? PrefsStore(),
        glass = !NativePlatform.isWeb && !NativePlatform.isAndroid,
        deviceName = _defaultDeviceName() {
    _loadFromStore();
  }

  final PrefsStore _store;
  Timer? _saveTimer;

  ThemeMode themeMode = ThemeMode.dark;
  ChatLayout chatLayout = ChatLayout.timeline;
  bool reduceMotion = false;

  /// 毛玻璃（背景模糊）。安卓默认关闭以省电。
  bool glass;

  /// F2：多成员同时流式输出（>=2）时自动降低背景模糊半径，保持高帧率。
  bool adaptiveGlassOnStream = true;

  /// 行内灰字淡入与采纳确认动效（当 reduceMotion=true 时自动降级）。
  bool autocompleteAnimations = true;

  /// Windows 桌面端点击关闭按钮时最小化到系统托盘，保持后台连接（右键托盘图标可完全退出）。
  bool closeToTray = true;

  /// 输入区显示旧版发送方式（接力、看板协作）。默认隐藏，只保留「对话 / 讨论 / 指挥」。
  bool showLegacySendModes = false;

  /// 宽屏的左侧栏 / 右侧协作面板是否展开。只负责记住（见 [rememberPanels]），
  /// 界面上的实时状态是 AppController 的 sidebarOpen / contextOpen。
  bool sidebarOpen = true;
  bool inspectorOpen = true;

  /// 不在应用里时（安卓在后台、电脑窗口没有焦点或缩到托盘），成员请求审批、向你提问、忙完了，发系统通知。
  bool systemNotifications = true;

  /// 本机缓存上限（MB）：打开过的圆桌、历史、回合过程和文件预览，超过时先删最久没用过的。
  int cacheLimitMB = defaultCacheLimitMB;
  static const defaultCacheLimitMB = 1024;
  static const cacheLimitChoicesMB = [512, 1024, 2048, 5120, 10240];

  /// 启动后（以及每隔半天）自动检查有没有新版本。
  bool autoCheckUpdates = true;

  /// 手动指定的更新服务器（`地址:端口`）和它的证书指纹；留空时用历史连接里的转发服务器或主机告诉的地址。
  String updateServer = '';
  String updateFingerprint = '';

  /// 安卓：应用在后台时保持与主机的连接（会有一条常驻通知），才能及时收到提醒。
  bool keepAliveInBackground = true;

  /// 安卓：成员工作时离开应用，自动缩成悬浮窗（画中画）显示进度。
  bool floatingWindow = true;

  /// 安卓 13+：已经请求过一次通知权限（之后只在设置里引导，不再反复弹窗）。
  bool notificationPermissionAsked = false;

  /// 前端 Tab 输入补全快捷键组合。
  AutocompleteShortcuts autocompleteShortcuts = const AutocompleteShortcuts();

  /// 上次看过“新功能”说明的客户端版本；升级后第一次进入工作区时展示一次。
  String? lastSeenVersion;

  /// 偏好文件在启动前就存在（是升级而不是全新安装）。
  bool hadPrefs = false;

  /// 偏好会落盘（测试环境不落盘，也不弹“新功能”）。
  bool get persistent => _store.enabled;

  /// 上次连接（或命令行 `--host` 预填）的主机地址。
  String serverUrl = 'http://127.0.0.1:18820/';
  List<String> recentHosts = const [];

  /// 历史连接，最近用过的在前。设备令牌不在这里，按地址保存在系统凭据里。
  List<SavedConnection> connections = const [];
  String deviceName;

  final _chatRecipients = <String, List<String>>{};
  final _independentChats = <String>{};
  final _lastProjects = <String, String>{};
  final _lastRooms = <String, Map<String, String>>{};

  String? lastProject(String host) => _lastProjects[host];
  String? lastRoom(String host, String project) => _lastRooms[host]?[project];

  void rememberWorkspace(String host, String project, String? room) {
    if (_lastProjects[host] == project && lastRoom(host, project) == room) return;
    _lastProjects[host] = project;
    final rooms = _lastRooms.putIfAbsent(host, () => {});
    if (room == null) {
      rooms.remove(project);
    } else {
      rooms[project] = room;
    }
    // A window may be closed immediately after a room switch.
    unawaited(flush());
  }

  List<String>? chatRecipients(String key) => _chatRecipients[key];

  void rememberChatRecipients(String key, List<String> recipients) {
    if (listEquals(recipients, _chatRecipients[key])) return;
    _chatRecipients[key] = List.unmodifiable(recipients);
    _scheduleSave();
  }

  bool allowChatMemberCalls(String key) => !_independentChats.contains(key);

  void setChatMemberCalls(String key, bool enabled) {
    final changed = enabled ? _independentChats.remove(key) : _independentChats.add(key);
    if (changed) _scheduleSave();
  }

  static const maxConnections = 12;

  void _loadFromStore() {
    final data = _store.readSync();
    if (data.isEmpty) return;
    hadPrefs = true;
    if (data['workspaces'] case final Map saved) {
      for (final MapEntry(:key, :value) in saved.entries) {
        if (key is! String || value is! Map) continue;
        if (value['project'] case final String project) _lastProjects[key] = project;
        if (value['rooms'] case final Map rooms) {
          _lastRooms[key] = {
            for (final entry in rooms.entries)
              if (entry.key is String && entry.value is String) entry.key as String: entry.value as String,
          };
        }
      }
    }
    if (data['chatRecipients'] case final Map selected) {
      for (final MapEntry(:key, :value) in selected.entries) {
        if (key is String && value is List) {
          _chatRecipients[key] = List.unmodifiable(value.whereType<String>().toSet());
        }
      }
    }
    if (data['independentChats'] case final List rooms) {
      _independentChats.addAll(rooms.whereType<String>());
    }
    if (data['lastSeenVersion'] is String) lastSeenVersion = data['lastSeenVersion'] as String;
    final tm = data['themeMode'];
    if (tm is String) {
      themeMode = ThemeMode.values.asNameMap()[tm] ?? themeMode;
    }
    final cl = data['chatLayout'];
    if (cl is String) {
      chatLayout = ChatLayout.values.asNameMap()[cl] ?? chatLayout;
    }
    if (data['reduceMotion'] is bool) reduceMotion = data['reduceMotion'] as bool;
    if (data['cacheLimitMB'] case final int mb when cacheLimitChoicesMB.contains(mb)) cacheLimitMB = mb;
    if (data['autoCheckUpdates'] is bool) autoCheckUpdates = data['autoCheckUpdates'] as bool;
    if (data['updateServer'] is String) updateServer = data['updateServer'] as String;
    if (data['updateFingerprint'] is String) updateFingerprint = data['updateFingerprint'] as String;
    if (data['glass'] is bool) glass = data['glass'] as bool;
    if (data['adaptiveGlassOnStream'] is bool) {
      adaptiveGlassOnStream = data['adaptiveGlassOnStream'] as bool;
    }
    if (data['autocompleteAnimations'] is bool) {
      autocompleteAnimations = data['autocompleteAnimations'] as bool;
    }
    if (data['closeToTray'] is bool) {
      closeToTray = data['closeToTray'] as bool;
    }
    if (data['showLegacySendModes'] is bool) {
      showLegacySendModes = data['showLegacySendModes'] as bool;
    }
    if (data['sidebarOpen'] is bool) sidebarOpen = data['sidebarOpen'] as bool;
    if (data['systemNotifications'] is bool) systemNotifications = data['systemNotifications'] as bool;
    if (data['keepAliveInBackground'] is bool) keepAliveInBackground = data['keepAliveInBackground'] as bool;
    if (data['floatingWindow'] is bool) floatingWindow = data['floatingWindow'] as bool;
    if (data['notificationPermissionAsked'] is bool) {
      notificationPermissionAsked = data['notificationPermissionAsked'] as bool;
    }
    if (data['inspectorOpen'] is bool) inspectorOpen = data['inspectorOpen'] as bool;
    if (data['autocompleteShortcuts'] is Map) {
      final sc = data['autocompleteShortcuts'] as Map;
      String? str(String k) => sc[k] is String ? sc[k] as String : null;
      autocompleteShortcuts = AutocompleteShortcuts(
        acceptAll: ShortcutBinding.fromWire(str('acceptAll')) ?? autocompleteShortcuts.acceptAll,
        acceptWord: ShortcutBinding.fromWire(str('acceptWord')) ?? autocompleteShortcuts.acceptWord,
        refreshPredict: ShortcutBinding.fromWire(str('refreshPredict')) ?? autocompleteShortcuts.refreshPredict,
        cycleStyle: ShortcutBinding.fromWire(str('cycleStyle')) ?? autocompleteShortcuts.cycleStyle,
        openSettings: ShortcutBinding.fromWire(str('openSettings')) ?? autocompleteShortcuts.openSettings,
      );
    }
    if (data['serverUrl'] is String && (data['serverUrl'] as String).trim().isNotEmpty) {
      serverUrl = data['serverUrl'] as String;
    }
    if (data['recentHosts'] is List) {
      recentHosts = [
        for (final h in data['recentHosts'] as List)
          if (h is String && h.trim().isNotEmpty) h.trim(),
      ].take(8).toList();
    }
    if (data['deviceName'] is String && (data['deviceName'] as String).trim().isNotEmpty) {
      deviceName = data['deviceName'] as String;
    }
    if (data['connections'] is List) {
      final seen = <String>{};
      connections = [
        for (final raw in data['connections'] as List)
          if (SavedConnection.fromJson(raw) case final c? when seen.add(c.url)) c,
      ].take(maxConnections).toList();
    } else {
      // 1.10 之前只记了地址：迁移成历史连接（名字留空，令牌仍按地址保存，所以照样能直接连）。
      final urls = <String>{
        ...recentHosts,
        if (data['serverUrl'] is String && serverUrl.trim().isNotEmpty) serverUrl.trim(),
      };
      connections = [for (final u in urls) SavedConnection(url: u)].take(maxConnections).toList();
    }
  }

  Map<String, Object?> toJson() => {
        'version': 1,
        'themeMode': themeMode.name,
        'chatLayout': chatLayout.name,
        'reduceMotion': reduceMotion,
        'cacheLimitMB': cacheLimitMB,
        'autoCheckUpdates': autoCheckUpdates,
        'updateServer': updateServer,
        'updateFingerprint': updateFingerprint,
        'glass': glass,
        'adaptiveGlassOnStream': adaptiveGlassOnStream,
        'autocompleteAnimations': autocompleteAnimations,
        'closeToTray': closeToTray,
        'showLegacySendModes': showLegacySendModes,
        'sidebarOpen': sidebarOpen,
        'systemNotifications': systemNotifications,
        'keepAliveInBackground': keepAliveInBackground,
        'floatingWindow': floatingWindow,
        'notificationPermissionAsked': notificationPermissionAsked,
        'inspectorOpen': inspectorOpen,
        'autocompleteShortcuts': {
          'acceptAll': autocompleteShortcuts.acceptAll.wire,
          'acceptWord': autocompleteShortcuts.acceptWord.wire,
          'refreshPredict': autocompleteShortcuts.refreshPredict.wire,
          'cycleStyle': autocompleteShortcuts.cycleStyle.wire,
          'openSettings': autocompleteShortcuts.openSettings.wire,
        },
        'serverUrl': serverUrl,
        'recentHosts': recentHosts,
        'connections': [for (final c in connections) c.toJson()],
        'deviceName': deviceName,
        'lastSeenVersion': ?lastSeenVersion,
        'chatRecipients': Map.of(_chatRecipients),
        'independentChats': _independentChats.toList(),
        'workspaces': {
          for (final host in _lastProjects.keys)
            host: {'project': _lastProjects[host], 'rooms': {...?_lastRooms[host]}},
        },
      };

  void _scheduleSave() {
    if (!_store.enabled) return;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 250), () {
      unawaited(_store.write(toJson()));
    });
  }

  /// 立即落盘（用于测试或退出前）。
  Future<void> flush() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    await _store.write(toJson());
  }

  void rememberHost(String url) => rememberConnection(url: url);

  /// 连接成功后记下这台主机，并把它移到历史连接的最前面。
  /// [name] 为 null 时保留原来的名字；主机信息为空时保留上次的。
  void rememberConnection({
    required String url,
    String? name,
    String hostName = '',
    String hostVersion = '',
    String? relayFingerprint,
  }) {
    final norm = url.trim();
    if (norm.isEmpty) return;
    final old = connectionFor(norm);
    final entry = SavedConnection(
      url: norm,
      name: (name ?? old?.name ?? '').trim(),
      hostName: hostName.isNotEmpty ? hostName : old?.hostName ?? '',
      hostVersion: hostVersion.isNotEmpty ? hostVersion : old?.hostVersion ?? '',
      lastUsed: DateTime.now(),
      relayFingerprint: relayFingerprint ?? old?.relayFingerprint ?? '',
    );
    connections = [entry, for (final c in connections) if (c.url != norm) c].take(maxConnections).toList();
    recentHosts = [norm, for (final h in recentHosts) if (h != norm) h].take(8).toList();
    serverUrl = norm;
    _scheduleSave();
    notifyListeners();
  }

  SavedConnection? connectionFor(String url) {
    final norm = url.trim();
    for (final c in connections) {
      if (c.url == norm) return c;
    }
    return null;
  }

  void renameConnection(String url, String name) {
    connections = [for (final c in connections) c.url == url.trim() ? c.copyWith(name: name.trim()) : c];
    _scheduleSave();
    notifyListeners();
  }

  /// 从历史连接里删掉（设备令牌由调用方另行清除）。
  void forgetConnection(String url) {
    final norm = url.trim();
    _lastProjects.remove(norm);
    _lastRooms.remove(norm);
    connections = [for (final c in connections) if (c.url != norm) c];
    recentHosts = [for (final h in recentHosts) if (h != norm) h];
    if (serverUrl == norm) serverUrl = connections.firstOrNull?.url ?? 'http://127.0.0.1:18820/';
    _scheduleSave();
    notifyListeners();
  }

  /// 记住侧栏 / 协作面板的展开状态。不通知监听者：收起面板只是一次布局动画，
  /// 不应该让整个应用（主题、所有 AppScope 依赖者）跟着重建。
  void rememberPanels({bool? sidebar, bool? inspector}) {
    if (sidebar != null) sidebarOpen = sidebar;
    if (inspector != null) inspectorOpen = inspector;
    _scheduleSave();
  }

  void resetAutocompleteShortcuts() {
    autocompleteShortcuts = const AutocompleteShortcuts();
    _scheduleSave();
    notifyListeners();
  }

  void update(void Function(AppSettings s) change) {
    change(this);
    _scheduleSave();
    notifyListeners();
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    super.dispose();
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
      final host = NativePlatform.localHostname;
      if (host.isNotEmpty && host != 'localhost') return '$host · $os';
    } on Object {
      // 部分平台拿不到主机名
    }
    return defaultTargetPlatform == TargetPlatform.android ? '我的 Android 手机' : '我的 $os';
  }
}
