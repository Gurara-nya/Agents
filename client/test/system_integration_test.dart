import 'package:agents_client/app.dart';
import 'package:agents_client/core/format.dart';
import 'package:agents_client/core/system_bridge.dart';
import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/notification_center.dart';
import 'package:agents_client/ui/sheets/host_folder_picker.dart';
import 'package:agents_client/ui/shell/pip_view.dart';
import 'package:agents_client/ui/widgets/ultra_switch.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

/// 系统集成：通知（审批按钮、收回、点开）、主机目录浏览、画中画悬浮窗。
class _FakeBridge extends SystemBridge {
  _FakeBridge() : super.test();

  final shown = <String, Map<String, Object?>>{};
  final cancelled = <String>[];
  String keepAliveText = '';

  @override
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
  }) async {
    shown[tag] = {
      'title': title,
      'body': body,
      'channel': channel,
      'roomId': roomId,
      'kind': kind,
      'actions': [for (final a in actions) a.id],
    };
  }

  @override
  Future<void> cancel(String tag) async {
    cancelled.add(tag);
    shown.remove(tag);
  }

  @override
  Future<void> setKeepAlive(bool enabled, {String text = ''}) async {
    keepAliveText = text;
  }

  @override
  Future<void> setPip(bool enabled) async {}

  @override
  Future<NotificationEvent?> takeLaunchNotification() async => null;

  @override
  Future<bool> requestNotificationPermission() async => true;
}

void main() {
  Future<void> pumpFor(WidgetTester tester, int ms) async {
    for (var i = 0; i < ms ~/ 50; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<AppController> openDemo(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const AgentsApp(demo: true));
    await waitForWorkspace(tester);
    return AppScope.read(tester.element(find.byType(WorkspaceShell)));
  }

  Future<void> close(WidgetTester tester, AppController app) async {
    await app.disconnect();
    await pumpFor(tester, 1000);
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(tester, 300);
  }

  test('选中的目录落在项目里时换算成项目相对路径（不区分大小写）', () {
    expect(relativeToRoot(r'D:\work\file-sync', r'D:\work\file-sync'), '');
    expect(relativeToRoot(r'D:\work\file-sync', r'd:\Work\file-sync\tests\unit'), 'tests/unit');
    expect(relativeToRoot(r'D:\work\file-sync\', r'D:\work\file-sync\src'), 'src');
    expect(relativeToRoot(r'D:\work\file-sync', r'D:\work\file-syncer'), isNull);
    expect(relativeToRoot(r'C:\', r'C:\Users'), 'Users');
    expect(relativeToRoot('/home/me/repo', '/home/me/repo/lib'), 'lib');
  });

  testWidgets('不在应用里时：新的审批发通知并带「允许一次 / 拒绝」，在别处处理掉后收回；在应用里不打扰', (tester) async {
    final app = await openDemo(tester);
    final seeded = app.pendingApprovals.value;
    expect(seeded, isNotEmpty, reason: '演示数据里 Sol 有一条待批准的命令');
    final a0 = seeded.first;
    app.pendingApprovals.value = const [];

    final bridge = _FakeBridge();
    final center = NotificationCenter(app, bridge: bridge, android: true, quietAfterConnect: Duration.zero)..start();
    addTearDown(center.dispose);

    // 在应用里：不发通知。
    app.pendingApprovals.value = [a0];
    expect(bridge.shown, isEmpty);
    app.pendingApprovals.value = const [];

    // 切到后台以后来的新审批：发通知，按钮是允许一次和拒绝。
    center.didChangeAppLifecycleState(AppLifecycleState.paused);
    final fresh = ApprovalRequest(
      id: 'fresh-1',
      roomId: a0.roomId,
      memberId: a0.memberId,
      action: '执行命令',
      detail: 'pytest -q tests/test_retry.py',
      options: const [
        PermissionOption(id: 'once', label: '允许一次', kind: PermissionKind.allowOnce),
        PermissionOption(id: 'always', label: '总是允许', kind: PermissionKind.allowAlways),
        PermissionOption(id: 'no', label: '拒绝', kind: PermissionKind.rejectOnce),
      ],
      createdAt: DateTime(2026, 12, 1),
    );
    app.pendingApprovals.value = [fresh];
    expect(bridge.shown.keys, ['approval:fresh-1']);
    expect(bridge.shown['approval:fresh-1']!['actions'], ['once', 'no']);
    expect(bridge.shown['approval:fresh-1']!['title'], contains('执行命令'));

    // 在电脑上处理掉了：手机上的通知自动收回。
    app.pendingApprovals.value = const [];
    expect(bridge.cancelled, contains('approval:fresh-1'));
    expect(bridge.shown, isEmpty);

    // 点开别的圆桌的提问通知：切到那张圆桌、打开协作面板的审批页。
    final other = app.projects.expand((p) => p.rooms).firstWhere((r) => r.id != app.roomId);
    bridge.emit(NotificationEvent(tag: 'question:q1', roomId: other.id, kind: 'question', targetId: 'q1'));
    await pumpFor(tester, 600);
    expect(app.roomId, other.id);
    expect(app.contextTab.value, ContextTab.approvals);
    await close(tester, app);
  });

  testWidgets('通知上的「允许一次」直接提交审批，成功后收回通知', (tester) async {
    final app = await openDemo(tester);
    final a0 = app.pendingApprovals.value.first;
    final allow = a0.options.firstWhere((o) => o.kind.isAllow);
    app.pendingApprovals.value = const [];
    final bridge = _FakeBridge();
    final center = NotificationCenter(app, bridge: bridge, android: true, quietAfterConnect: Duration.zero)..start();
    addTearDown(center.dispose);
    center.didChangeAppLifecycleState(AppLifecycleState.paused);
    app.pendingApprovals.value = [a0];
    expect(bridge.shown.keys, ['approval:${a0.id}']);

    bridge.emit(NotificationEvent(tag: 'approval:${a0.id}', roomId: a0.roomId, kind: 'approval', targetId: a0.id, optionId: allow.id));
    await pumpFor(tester, 1500);
    expect(bridge.cancelled, contains('approval:${a0.id}'));
    expect(bridge.shown.containsKey('approval:${a0.id}'), isFalse, reason: '提交成功，不会改成“没能提交”的通知');
    await close(tester, app);
  });

  testWidgets('不在应用里时，当前圆桌的成员都忙完了发一条进度通知；回到应用就收掉', (tester) async {
    final app = await openDemo(tester);
    final bridge = _FakeBridge();
    final center = NotificationCenter(app, bridge: bridge, android: true, quietAfterConnect: Duration.zero)..start();
    addTearDown(center.dispose);
    final sol = app.member('sol')!;
    sol.value = sol.value.copyWith(status: MemberStatus.streaming);
    app.presenceTick.value++;
    center.didChangeAppLifecycleState(AppLifecycleState.paused);
    for (final m in app.members) {
      m.value = m.value.copyWith(status: MemberStatus.idle);
    }
    app.presenceTick.value++;
    final tag = 'done:${app.roomId}';
    expect(bridge.shown[tag]?['channel'], 'updates');
    center.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(bridge.cancelled, contains(tag));
    await close(tester, app);
  });

  testWidgets('后台换圆桌不会误报“忙完了”；关掉系统通知时已发的通知一并收回', (tester) async {
    final app = await openDemo(tester);
    final bridge = _FakeBridge();
    final center = NotificationCenter(app, bridge: bridge, android: true, quietAfterConnect: Duration.zero)..start();
    addTearDown(center.dispose);
    final sol = app.member('sol')!;
    sol.value = sol.value.copyWith(status: MemberStatus.streaming);
    app.presenceTick.value++;
    center.didChangeAppLifecycleState(AppLifecycleState.paused);

    // 切到另一张圆桌（成员状态换成那张圆桌的，都空闲）：不是“忙完了”。
    final other = app.projects.expand((p) => p.rooms).firstWhere((r) => r.id != app.roomId);
    // 连主机时 selectRoom 先把成员状态换成新圆桌缓存的状态（这里都空闲），再通知界面。
    for (final m in app.members) {
      m.value = m.value.copyWith(status: MemberStatus.idle);
    }
    app.selectRoom(other.id, syncProject: true);
    app.presenceTick.value++;
    expect(bridge.shown.keys.where((k) => k.startsWith('done:')), isEmpty);

    final a0 = app.pendingApprovals.value.first;
    final fresh = ApprovalRequest(
      id: 'fresh-2',
      roomId: a0.roomId,
      memberId: a0.memberId,
      action: a0.action,
      detail: a0.detail,
      options: a0.options,
      createdAt: DateTime(2026, 12, 1),
    );
    app.pendingApprovals.value = [...app.pendingApprovals.value, fresh];
    expect(bridge.shown.keys, contains('approval:fresh-2'));
    app.settings.update((s) => s.systemNotifications = false);
    expect(bridge.shown, isEmpty);
    app.settings.update((s) => s.systemNotifications = true);
    await close(tester, app);
  });

  testWidgets('手机上浏览主机的目录：常用位置 → 磁盘 → 文件夹，已打开的项目有标记，选中后返回绝对路径', (tester) async {
    final app = await openDemo(tester);
    final ctx = tester.element(find.byType(WorkspaceShell));
    String? picked;
    var done = false;
    showHostFolderPicker(ctx).then((v) {
      picked = v;
      done = true;
    });
    await pumpFor(tester, 800);
    expect(find.text('常用位置'), findsWidgets);
    expect(find.text('已打开的项目'), findsOneWidget);
    final list = find.descendant(of: find.byType(HostFolderPicker), matching: find.byType(Scrollable)).last;
    await tester.scrollUntilVisible(find.text('磁盘'), 120, scrollable: list);
    await tester.scrollUntilVisible(find.text('D:').last, 120, scrollable: list);
    await pumpFor(tester, 200);

    Finder inPicker(String text) => find.descendant(of: find.byType(HostFolderPicker), matching: find.text(text));
    await tester.tap(inPicker('D:').last);
    await pumpFor(tester, 600);
    await tester.tap(inPicker('work'));
    await pumpFor(tester, 600);
    expect(find.text('已打开'), findsWidgets, reason: 'file-sync 是已经打开的演示项目');
    await tester.tap(inPicker('file-sync'));
    await pumpFor(tester, 600);
    expect(find.text('已经打开过的项目'), findsOneWidget);
    expect(find.text('上一级'), findsOneWidget);

    await tester.tap(find.text('选择这个文件夹'));
    await pumpFor(tester, 600);
    expect(done, isTrue);
    expect(picked, r'D:\work\file-sync');
    await close(tester, app);
  });

  testWidgets('项目可按名字搜索，其他项目开始工作时会显示活动状态', (tester) async {
    final app = await openDemo(tester);
    final other = app.projects.firstWhere((p) => p.id != app.projectId && p.rooms.isNotEmpty);
    app.registerProject(other.copyWith(rooms: [
      other.rooms.first.copyWith(active: true),
      ...other.rooms.skip(1),
    ]));
    await pumpFor(tester, 350);
    if (find.byTooltip('稍后处理').evaluate().isNotEmpty) {
      await tester.tap(find.byTooltip('稍后处理'));
      await pumpFor(tester, 350);
    }
    await tester.tap(find.byTooltip('切换项目'));
    await pumpFor(tester, 450);
    final query = find.byKey(const ValueKey('project-switch-search'));
    await tester.enterText(query, '__unmatched__');
    await pumpFor(tester, 150);
    expect(find.text('没有匹配的项目'), findsOneWidget);
    await tester.enterText(query, other.name);
    await pumpFor(tester, 150);
    final row = find.widgetWithText(ListTile, other.name);
    expect(find.descendant(of: row, matching: find.text('1 桌进行中')), findsOneWidget);
    await tester.tap(row);
    await pumpFor(tester, 450);
    expect(app.projectId, other.id);
    expect(app.roomId, other.rooms.first.id);
    await close(tester, app);
  });

  testWidgets('Ultra 短拖回弹，完整滑动才提交，主题随主机状态切换', (tester) async {
    final app = await openDemo(tester);
    final slider = find.byType(UltraSwitch);
    final thumb = find.byKey(const ValueKey('ultra-thumb'));
    final normal = tester.element(slider).colors.accent;
    expect(tester.getCenter(slider).dy, greaterThan(700));
    await tester.drag(thumb, const Offset(55, 0));
    await pumpFor(tester, 500);
    expect(app.hostSettingsDoc.value!.ultraMode, isFalse);
    await tester.drag(thumb, const Offset(220, 0));
    await pumpFor(tester, 800);
    expect(app.hostSettingsDoc.value!.ultraMode, isTrue);
    expect(tester.element(slider).colors.accent, isNot(normal));
    await tester.drag(thumb, const Offset(-220, 0));
    await pumpFor(tester, 800);
    expect(app.hostSettingsDoc.value!.ultraMode, isFalse);
    expect(tester.element(slider).colors.accent, normal);
    await close(tester, app);
  });

  testWidgets('用量胶囊展开本桌统计，输入框位置和草稿不变，Esc 收起', (tester) async {
    final app = await openDemo(tester);
    final field = find.byType(TextField).last;
    await tester.enterText(field, '还没发出的草稿');
    await pumpFor(tester, 500);
    final before = tester.getRect(field);
    final capsule = find.textContaining('Token · ');
    expect(tester.getBottomLeft(capsule).dy, lessThan(before.top));
    await tester.tap(capsule);
    await pumpFor(tester, 500);
    expect(find.text('本桌用量'), findsOneWidget);
    expect(find.text(formatTokenCount(app.roomTokens.value!)), findsOneWidget);
    expect(find.text('输入'), findsOneWidget);
    expect(find.text('输出'), findsOneWidget);
    expect(tester.getRect(field), before);
    expect(find.text('还没发出的草稿'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await pumpFor(tester, 50);
    await tester.tap(capsule);
    await pumpFor(tester, 500);
    expect(find.text('本桌用量'), findsOneWidget);
    await tester.tapAt(const Offset(300, 300));
    await pumpFor(tester, 500);
    expect(find.text('本桌用量'), findsNothing);
    await close(tester, app);
  });

  testWidgets('窄屏输入区在键盘上方可滚动，跨过换行宽度保留编辑状态', (tester) async {
    final app = await openDemo(tester);
    tester.view.physicalSize = const Size(390, 740);
    await pumpFor(tester, 700);
    if (find.byType(TextField).hitTestable().evaluate().isEmpty) {
      await tester.tap(find.text('重试机制设计').hitTestable().first);
      await pumpFor(tester, 750);
    }
    final field = find.byType(TextField).hitTestable().last;
    await tester.enterText(field, '草稿文字');
    final edit = tester.state(find.byType(EditableText).hitTestable().last);
    tester.view.physicalSize = const Size(580, 740);
    await pumpFor(tester, 600);
    expect(tester.state(find.byType(EditableText).hitTestable().last), same(edit));
    tester.view.physicalSize = const Size(320, 500);
    tester.view.viewInsets = const FakeViewPadding(bottom: 245);
    await pumpFor(tester, 600);
    expect(find.text('草稿文字').hitTestable(), findsOneWidget);
    final token = find.byTooltip('查看 Token 统计');
    await tester.ensureVisible(token);
    await pumpFor(tester, 300);
    expect(token.hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(token).dy, greaterThanOrEqualTo(58));
    await close(tester, app);
  });

  testWidgets('输入框、Android 小窗和通知使用同一个 Token 读数', (tester) async {
    final app = await openDemo(tester);
    final bridge = _FakeBridge();
    final center = NotificationCenter(app, bridge: bridge, android: true)..start();
    addTearDown(center.dispose);
    app.roomTokens.value = 12345;
    await pumpFor(tester, 600);
    expect(find.text('Token · 12,345'), findsOneWidget);
    expect(bridge.keepAliveText, contains('12,345 Token'));

    SystemBridge.instance.pipMode.value = true;
    addTearDown(() => SystemBridge.instance.pipMode.value = false);
    await pumpFor(tester, 600);
    expect(find.descendant(of: find.byType(PipStatusView), matching: find.text('Token · 12,345')), findsOneWidget);
    app.roomTokens.value = 23456;
    await pumpFor(tester, 600);
    expect(find.descendant(of: find.byType(PipStatusView), matching: find.text('Token · 23,456')), findsOneWidget);
    expect(bridge.keepAliveText, contains('23,456 Token'));
    await close(tester, app);
  });

  testWidgets('画中画悬浮窗：只显示进度卡片，原界面保留状态；退出后原样恢复', (tester) async {
    final app = await openDemo(tester);
    expect(find.byType(WorkspaceShell), findsOneWidget);
    SystemBridge.instance.pipMode.value = true;
    addTearDown(() => SystemBridge.instance.pipMode.value = false);
    await pumpFor(tester, 300);
    expect(find.byType(PipStatusView), findsOneWidget);
    expect(find.byType(WorkspaceShell), findsNothing, reason: '原界面在后台保持，不显示');
    expect(find.byType(WorkspaceShell, skipOffstage: false), findsOneWidget);
    expect(tester.takeException(), isNull);

    SystemBridge.instance.pipMode.value = false;
    await pumpFor(tester, 300);
    expect(find.byType(PipStatusView), findsNothing);
    expect(find.byType(WorkspaceShell), findsOneWidget);
    await close(tester, app);
  });

  test('通知事件只接受带标识的数据', () {
    expect(NotificationEvent.fromMap(null), isNull);
    expect(NotificationEvent.fromMap({'roomId': 'r'}), isNull);
    final e = NotificationEvent.fromMap({'tag': 'approval:a', 'roomId': 'r', 'kind': 'approval', 'targetId': 'a', 'optionId': ''})!;
    expect(e.optionId, isNull);
    expect(e.targetId, 'a');
  });

  testWidgets('没有原生实现的平台上调用静默失败', (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agents/window'),
      (call) async => throw MissingPluginException(),
    );
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('agents/window'), null));
    expect(await SystemBridge.instance.notificationsAllowed(), isFalse);
    expect(await SystemBridge.instance.enterPip(), isFalse);
    await SystemBridge.instance.show(tag: 't', title: 'x', body: 'y');
  });
}
