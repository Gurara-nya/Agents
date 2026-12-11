import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../core/format.dart';
import '../core/system_bridge.dart';
import '../data/models.dart';
import 'app_controller.dart';

/// 系统通知、后台保持连接与悬浮窗。
///
/// * 你不在应用里（安卓切到后台、电脑窗口没有焦点或缩到托盘）时：成员请求审批、向你提问、
///   当前圆桌的成员都忙完了，发系统通知；审批通知上直接有「允许一次 / 拒绝」；
///   事情在别处处理掉了，通知自动收回；点开通知回到对应圆桌。
/// * 安卓：应用离开前台时启动前台服务保持与主机的连接（否则系统几分钟后就冻结应用，收不到提醒）；
///   成员在工作时离开应用，自动缩成画中画悬浮窗显示进度。都可以在设置里关掉。
class NotificationCenter with WidgetsBindingObserver {
  NotificationCenter(
    this.app, {
    SystemBridge? bridge,
    bool? android,
    this.quietAfterConnect = const Duration(seconds: 4),
  })  : bridge = bridge ?? SystemBridge.instance,
        _android = android ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  final AppController app;
  final SystemBridge bridge;
  final bool _android;

  /// 刚连上主机后的这段时间里，主机推来的已有审批 / 提问只记下、不当作新提醒。
  final Duration quietAfterConnect;

  bool _foreground = true;
  bool _wasConnected = false;
  DateTime _quietUntil = DateTime.fromMillisecondsSinceEpoch(0);
  final Set<String> _seen = {};
  final Set<String> _posted = {};
  int _busy = 0;
  String? _busyRoom;
  bool _notificationsOn = true;

  /// 被点通知冷启动时，那条通知要等连上主机、圆桌加载出来以后再处理。
  NotificationEvent? _pendingTap;
  bool _started = false;
  StreamSubscription<NotificationEvent>? _sub;
  (bool, String)? _lastKeepAlive;
  bool? _lastPip;

  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    app.pendingApprovals.addListener(_onApprovals);
    app.pendingQuestions.addListener(_onQuestions);
    app.presenceTick.addListener(_onPresence);
    app.roomTokens.addListener(_sync);
    app.addListener(_onApp);
    app.settings.addListener(_onSettings);
    _notificationsOn = app.settings.systemNotifications;
    _sub = bridge.events.listen((e) => unawaited(handle(e)));
    _onApp();
    // 开始之前就有的审批 / 提问：记为已看到（你就在应用里）。
    _onApprovals();
    _onQuestions();
    unawaited(bridge.takeLaunchNotification().then((e) {
      if (e == null) return;
      if (app.connected) {
        unawaited(handle(e));
      } else {
        _pendingTap = e;
      }
    }));
  }

  void dispose() {
    if (!_started) return;
    WidgetsBinding.instance.removeObserver(this);
    app.pendingApprovals.removeListener(_onApprovals);
    app.pendingQuestions.removeListener(_onQuestions);
    app.presenceTick.removeListener(_onPresence);
    app.roomTokens.removeListener(_sync);
    app.removeListener(_onApp);
    app.settings.removeListener(_onSettings);
    unawaited(_sub?.cancel());
  }

  bool get _enabled => app.settings.systemNotifications && app.connected;

  void _onSettings() {
    final on = app.settings.systemNotifications;
    if (_notificationsOn && !on) {
      // 关掉系统通知：已经发出去的也一并收回。
      for (final tag in _posted) {
        unawaited(bridge.cancel(tag));
      }
      _posted.clear();
    }
    _notificationsOn = on;
    _sync();
  }
  bool get _quiet => DateTime.now().isBefore(_quietUntil);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) {
      // 回到应用：“忙完了”这类提醒已经没用了，收掉；审批、提问的通知留着，处理掉时自动收回。
      for (final tag in _posted.where((t) => t.startsWith('done:')).toList()) {
        _posted.remove(tag);
        unawaited(bridge.cancel(tag));
      }
    }
  }

  void _onApp() {
    final connected = app.connected;
    if (connected && !_wasConnected) {
      // 刚连上（或重连）：主机会把已有的审批、提问一次性推过来，这几秒内只记下，不当作新提醒。
      _quietUntil = DateTime.now().add(quietAfterConnect);
      _busy = _busyCount();
      _busyRoom = app.roomId;
      if (_android && app.settings.systemNotifications && !app.isDemo && !app.settings.notificationPermissionAsked) {
        app.settings.update((s) => s.notificationPermissionAsked = true);
        unawaited(bridge.requestNotificationPermission());
      }
    } else if (!connected && _wasConnected) {
      for (final tag in _posted) {
        unawaited(bridge.cancel(tag));
      }
      _posted.clear();
      _seen.clear();
    }
    _wasConnected = connected;
    if (connected && app.roomId != _busyRoom) {
      // 换了圆桌：成员状态换成了那张圆桌的，重新计数，不能和上一张圆桌比。
      _busy = _busyCount();
      _busyRoom = app.roomId;
    }
    final tap = _pendingTap;
    if (connected && tap != null && (tap.roomId == null || app.roomById(tap.roomId!) != null)) {
      _pendingTap = null;
      unawaited(handle(tap));
    }
    _sync();
  }

  int _busyCount() {
    var n = 0;
    for (final m in app.members) {
      final s = m.value.status;
      if (s.isBusy || s == MemberStatus.queued) n++;
    }
    return n;
  }

  void _onPresence() {
    final busy = _busyCount();
    final rid = app.roomId;
    if (rid != _busyRoom) {
      _busy = busy;
      _busyRoom = rid;
      _sync();
      return;
    }
    if (_busy > 0 && busy == 0 && rid != null && _enabled && !_foreground && !_quiet) {
      final room = app.roomById(rid)?.name ?? '圆桌';
      _post(
        tag: 'done:$rid',
        title: '$room：成员都忙完了',
        body: '点开查看这一轮的结果',
        channel: 'updates',
        roomId: rid,
        kind: 'done',
      );
    }
    _busy = busy;
    _sync();
  }

  void _onApprovals() {
    final current = app.pendingApprovals.value;
    _retract('approval:', {for (final a in current) a.id});
    for (final a in current) {
      if (!_seen.add('approval:${a.id}') || _foreground || !_enabled || _quiet) continue;
      final name = app.nameOf(a.memberId);
      final allow = a.options.where((o) => o.kind == PermissionKind.allowOnce).firstOrNull;
      final reject = a.options.where((o) => o.kind == PermissionKind.rejectOnce).firstOrNull;
      final detail = a.detail.trim().isEmpty ? (a.reason ?? '') : a.detail.trim();
      _post(
        tag: 'approval:${a.id}',
        title: '$name 请求批准：${a.action}',
        body: detail.length > 400 ? '${detail.substring(0, 400)}…' : detail,
        subtext: app.roomById(a.roomId)?.name,
        roomId: a.roomId,
        kind: 'approval',
        targetId: a.id,
        actions: [
          if (allow != null) NotificationAction(allow.id, allow.label.isEmpty ? '允许一次' : allow.label),
          if (reject != null) NotificationAction(reject.id, reject.label.isEmpty ? '拒绝' : reject.label),
        ],
      );
    }
    _sync();
  }

  void _onQuestions() {
    final current = app.pendingQuestions.value;
    _retract('question:', {for (final q in current) q.id});
    for (final q in current) {
      if (!_seen.add('question:${q.id}') || _foreground || !_enabled || _quiet) continue;
      final text = q.questions.map((f) => f.question.trim()).where((t) => t.isNotEmpty).join('\n');
      _post(
        tag: 'question:${q.id}',
        title: '${app.nameOf(q.memberId)} 问你',
        body: text.isEmpty ? '点开回答' : (text.length > 400 ? '${text.substring(0, 400)}…' : text),
        subtext: app.roomById(q.roomId)?.name,
        roomId: q.roomId,
        kind: 'question',
        targetId: q.id,
      );
    }
    _sync();
  }

  /// 在别处处理掉的审批 / 提问：收回它的通知。
  void _retract(String prefix, Set<String> alive) {
    for (final tag in _posted.where((t) => t.startsWith(prefix)).toList()) {
      if (alive.contains(tag.substring(prefix.length))) continue;
      _posted.remove(tag);
      unawaited(bridge.cancel(tag));
    }
  }

  void _post({
    required String tag,
    required String title,
    required String body,
    String channel = 'attention',
    String? subtext,
    String? roomId,
    String? kind,
    String? targetId,
    List<NotificationAction> actions = const [],
  }) {
    _posted.add(tag);
    unawaited(bridge.show(
      tag: tag,
      title: title,
      body: body,
      channel: channel,
      subtext: subtext,
      roomId: roomId,
      kind: kind,
      targetId: targetId,
      actions: actions,
    ));
  }

  /// 点开通知、或点了通知上的审批按钮。
  @visibleForTesting
  Future<void> handle(NotificationEvent e) async {
    if (e.optionId != null && e.kind == 'approval' && e.targetId != null) {
      final a = app.pendingApprovals.value.where((x) => x.id == e.targetId).firstOrNull;
      _posted.remove(e.tag);
      if (a == null) {
        await bridge.cancel(e.tag);
        return;
      }
      try {
        await app.resolveApproval(a, e.optionId!);
        await bridge.cancel(e.tag);
      } on Object catch (err) {
        _post(
          tag: e.tag,
          title: '没能提交审批',
          body: '$err',
          roomId: a.roomId,
          kind: 'approval',
          targetId: a.id,
        );
      }
      return;
    }
    _posted.remove(e.tag);
    final rid = e.roomId;
    if (rid != null && app.roomById(rid) != null && app.roomId != rid) app.selectRoom(rid, syncProject: true);
    if (e.kind == 'approval' || e.kind == 'question') app.showContext(ContextTab.approvals);
  }

  /// 安卓：后台保持连接（常驻通知里写着现在的进度）、成员工作时离开应用自动缩成悬浮窗。
  void _sync() {
    if (!_android) return;
    final live = app.connected && !app.isDemo;
    final busy = _busyCount();
    final pending = app.pendingApprovals.value.length + app.pendingQuestions.value.length;
    final text = [
      if (app.roomTokens.value case final tokens?) '${formatTokenCount(tokens)} Token',
      if (busy > 0) '$busy 位成员在工作',
      if (pending > 0) '$pending 项需要你处理',
    ].join(' · ');
    final keep = (live && app.settings.keepAliveInBackground, text.isEmpty ? '成员需要你审批或回答时，会在这里提醒你' : text);
    if (keep != _lastKeepAlive) {
      _lastKeepAlive = keep;
      unawaited(bridge.setKeepAlive(keep.$1, text: keep.$2));
    }
    final pip = live && app.settings.floatingWindow && (busy > 0 || pending > 0);
    if (pip != _lastPip) {
      _lastPip = pip;
      unawaited(bridge.setPip(pip));
    }
  }
}
