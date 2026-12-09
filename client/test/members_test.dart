import 'dart:async';

import 'package:agents_client/app.dart';
import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/ui/sheets/member_admin.dart';
import 'package:agents_client/ui/sheets/member_sheet.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

/// 成员档案、圆桌名单与工作目录：演示后端的语义（对齐 AgentsHost 0.5.0）和界面流程。
void main() {
  test('内置席位改名后头像随名称更新并保留席位配色', () {
    final gradient = memberStyle('astra').gradient;
    addTearDown(() => registerMemberLook('astra', name: 'Astra', builtin: true));
    registerMemberLook('astra', name: 'Luna', builtin: true);
    expect(memberStyle('astra').glyph, 'L');
    expect(memberStyle('astra').gradient, gradient);
  });

  Matcher throwsCode(String code) =>
      throwsA(isA<BackendException>().having((e) => e.code, 'code', code));

  group('演示后端 · 成员与目录', () {
    late MockBackend b;
    late List<BackendEvent> events;
    late StreamSubscription<BackendEvent> sub;

    setUp(() {
      b = MockBackend();
      events = [];
      sub = b.events.listen(events.add);
    });

    tearDown(() async {
      await sub.cancel();
      await b.close();
    });

    test('DS 席位使用原生模型目录、思考强度与审批档位', () async {
      final catalog = await b.modelCatalog(Vendor.deepseek);
      final model = catalog.models.first;
      final opts = await b.agentOptions(Vendor.deepseek, model);
      expect(opts.reasoningEfforts, contains('off'));
      final member = await b.inviteMember('r-resume',
          profile: ProfileDraft(id: 'ds-seat', name: 'Luna', vendor: Vendor.deepseek, model: model));
      final prior = await b.agentSettings('r-resume', member.id);
      final saved = await b.updateAgentSettings('r-resume', member.id,
          {'permissionPreset': 'handsOff', 'reasoningEffort': 'off'}, etag: prior.etag);
      expect(saved.effective['accessMode'], 'workspace-write');
      expect(saved.applied?['dshApprovalPolicy'], 'never');
      expect(saved.applied?['reasoningEffort'], 'off');
      expect(saved.inferPermissionPreset(), 'handsOff');
    });

    test('邀请已有角色：加入名单、广播花名册，工作目录默认是圆桌项目根目录', () async {
      final m = await b.inviteMember('r-retry', memberId: 'backend-review');
      expect(m.name, '后端审阅员');
      expect(m.workspace?.configuredCwd, r'D:\work\file-sync');
      expect(m.workspace?.sourceMode, 'roomProject');
      final room = (await b.loadRoom('r-retry')).room;
      expect(room.memberIds, contains('backend-review'));
      await pumpEventQueue();
      expect(events.whereType<RosterChanged>().single.memberIds, contains('backend-review'));
      // 已归档的角色不能参会。
      await expectLater(b.inviteMember('r-retry', memberId: 'ux-critic'), throwsCode('member_unavailable'));
    });

    test('新建并邀请到指定子目录；不存在的目录报 directory_not_found', () async {
      await expectLater(
        b.inviteMember(
          'r-resume',
          profile: const ProfileDraft(name: '安全审阅员', vendor: Vendor.google, model: 'gemini-4-pro'),
          workspace: const WorkspaceTarget(relativePath: 'no/such/dir'),
        ),
        throwsCode('directory_not_found'),
      );
      final m = await b.inviteMember(
        'r-resume',
        profile: const ProfileDraft(id: 'sec-review', name: '安全审阅员', vendor: Vendor.google, model: 'gemini-4-pro'),
        workspace: const WorkspaceTarget(relativePath: 'src/sync'),
      );
      expect(m.id, 'sec-review');
      expect(m.workspace?.configuredCwd, r'D:\work\file-sync\src\sync');
      expect(m.workspace?.assigned, isTrue);
      expect((await b.getProfile('sec-review')).instructions, '');
    });

    test('已有会话的成员换目录必须显式开启新会话；旧会话进历史；过期 ETag 返回 412', () async {
      final ws = await b.memberWorkspace('r-retry', 'carbon');
      expect(ws.bound, isTrue);
      await expectLater(
        b.setWorkspace('r-retry', 'carbon', const WorkspaceTarget(relativePath: 'src'), etag: ws.etag),
        throwsCode('session_rebind_required'),
      );
      final moved = await b.setWorkspace(
        'r-retry',
        'carbon',
        const WorkspaceTarget(relativePath: 'src'),
        etag: ws.etag,
        newSession: true,
      );
      expect(moved.configuredCwd, r'D:\work\file-sync\src');
      expect(moved.bound, isFalse);
      expect(moved.etag, isNot(ws.etag));
      final past = await b.pastSessions('r-retry', 'carbon');
      expect(past.single.sessionId, ws.nativeSessionId);
      expect(past.single.workspace?.configuredCwd, r'D:\work\file-sync');
      // 旧 ETag 已过期。
      await expectLater(
        b.setWorkspace('r-retry', 'carbon', const WorkspaceTarget(relativePath: 'docs'), etag: ws.etag),
        throwsA(isA<BackendException>().having((e) => e.status, 'status', 412)),
      );
      // 绝对路径由宿主匹配到项目。
      final abs = await b.setWorkspace('r-retry', 'carbon', const WorkspaceTarget(cwd: r'D:\work\file-sync\docs'),
          etag: moved.etag);
      expect(abs.relativePath, 'docs');
      await expectLater(
        b.setWorkspace('r-retry', 'carbon', const WorkspaceTarget(cwd: r'E:\elsewhere'), etag: abs.etag),
        throwsCode('workspace_not_registered'),
      );
    });

    test('忙碌或持有写锁的成员不能移出；空闲成员可以移出并保留历史', () async {
      final sol = await b.memberWorkspace('r-retry', 'sol');
      // 种子里 Sol 正等待审批，且持有 file-sync 的写锁。
      await expectLater(b.removeMember('r-retry', 'sol', etag: sol.etag), throwsCode('member_busy'));
      final carbon = await b.memberWorkspace('r-retry', 'carbon');
      await b.removeMember('r-retry', 'carbon', etag: carbon.etag);
      final room = (await b.loadRoom('r-retry')).room;
      expect(room.memberIds, isNot(contains('carbon')));
      expect(room.sessions['carbon'], isNotNull, reason: '移出不清除原会话，重新加入可续接');
    });

    test('档案：ETag 校验、使用中不能归档、内置成员不能归档、恢复', () async {
      final p = await b.getProfile('backend-review');
      final edited = await b.updateProfile('backend-review', {'description': '只看接口'}, etag: p.etag);
      expect(edited.revision, p.revision + 1);
      await expectLater(
        b.updateProfile('backend-review', {'description': '再改'}, etag: p.etag),
        throwsA(isA<BackendException>().having((e) => e.conflict, 'conflict', isTrue)),
      );
      final astra = await b.getProfile('astra');
      await expectLater(b.updateProfile('astra', {'archived': true}, etag: astra.etag), throwsCode('system_member'));
      await b.inviteMember('r-release', memberId: 'backend-review');
      await expectLater(
        b.updateProfile('backend-review', {'archived': true}, etag: edited.etag),
        throwsCode('member_in_use'),
      );
      final ux = await b.getProfile('ux-critic');
      final restored = await b.updateProfile('ux-critic', {'archived': false}, etag: ux.etag);
      expect(restored.archived, isFalse);
      expect((await b.listProfiles()).map((p) => p.id), contains('ux-critic'));
    });

    test('目录浏览与新建；模型目录刷新后来自运行时', () async {
      final root = await b.listDirectory('p-sync', '');
      expect(root.items.map((e) => e.name), containsAll(['src', 'tests', 'docs']));
      final created = await b.makeDirectory('p-sync', 'src/sync/retry');
      expect(created, 'src/sync/retry');
      expect((await b.listDirectory('p-sync', 'src/sync')).items.map((e) => e.name), contains('retry'));
      final configured = await b.modelCatalog(Vendor.google);
      expect(configured.native, isFalse);
      final refreshed = await b.modelCatalog(Vendor.google, refresh: true);
      expect(refreshed.native, isTrue);
      expect(refreshed.models, contains('gemini-4-flash'));
    });
  });

  testWidgets('邀请、换目录、历史会话、移出与新建角色（演示模式）', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    Future<void> pumpFor(Duration d) async {
      for (var i = 0; i < d.inMilliseconds ~/ 50; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.pumpWidget(const AgentsApp());
    await pumpFor(const Duration(milliseconds: 600));
    await tester.tap(find.text('进入演示模式'));
    await waitForWorkspace(tester);
    await tester.tap(find.byTooltip('稍后处理'));
    await pumpFor(const Duration(milliseconds: 600));
    final ctx = tester.element(find.byType(WorkspaceShell));
    final app = AppScope.read(ctx);

    // 1. 邀请已有角色：唯一的候选“后端审阅员”默认选中。
    await tester.tap(find.byTooltip('邀请成员到本桌'));
    await pumpFor(const Duration(milliseconds: 800));
    expect(find.text('后端审阅员'), findsOneWidget);
    await tester.tap(find.text('邀请加入'));
    await pumpFor(const Duration(milliseconds: 900));
    expect(app.room!.memberIds, contains('backend-review'));
    expect(find.text('后端审阅员'), findsWidgets, reason: '侧栏名单和输入区收件人里出现新成员');

    // 2. 目录总览：Sol 在 tests 子目录。
    await tester.tap(find.byTooltip('成员与工作目录'));
    await pumpFor(const Duration(milliseconds: 600));
    expect(find.text(r'D:\work\file-sync\tests'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭').last);
    await pumpFor(const Duration(milliseconds: 500));

    // 3. 打开 Carbon 的成员详情：当前原生会话与目录。
    unawaited(showMemberSheet(ctx, 'carbon'));
    await pumpFor(const Duration(milliseconds: 700));
    expect(find.textContaining('6f1c2b7e'), findsOneWidget, reason: '会话 ID 行');

    // 4. 在详情之上换目录：进入 src，确认“开启新会话并切换”；详情随之更新，旧会话进入历史。
    unawaited(showWorkspaceEditor(ctx, 'carbon'));
    await pumpFor(const Duration(milliseconds: 700));
    expect(find.text('Carbon 的工作目录'), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(DirectoryPicker), matching: find.text('src')));
    await pumpFor(const Duration(milliseconds: 500));
    expect(find.descendant(of: find.byType(DirectoryPicker), matching: find.text('sync')), findsOneWidget);
    await tester.tap(find.text('开启新会话并切换'));
    await pumpFor(const Duration(milliseconds: 900));
    final ws = app.workspaceOf('r-retry', 'carbon')!;
    expect(ws.relativePath, 'src');
    expect(ws.bound, isFalse);
    expect(find.text(r'D:\work\file-sync\src'), findsOneWidget);
    expect(find.textContaining('6f1c2b7e'), findsNothing, reason: '旧会话不再显示为当前会话');
    await tester.tap(find.text('历史会话'));
    await pumpFor(const Duration(milliseconds: 500));
    expect(find.textContaining('6f1c2b7e'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭').last);
    await pumpFor(const Duration(milliseconds: 500));

    // 5. 把后端审阅员移出本桌。
    unawaited(showMemberSheet(ctx, 'backend-review'));
    await pumpFor(const Duration(milliseconds: 700));
    await tester.tap(find.text('移出本桌'));
    await pumpFor(const Duration(milliseconds: 500));
    await tester.tap(find.widgetWithText(FilledButton, '移出'));
    await pumpFor(const Duration(milliseconds: 900));
    expect(app.room!.memberIds, isNot(contains('backend-review')));

    // 6. 新建角色并邀请：模型从目录自动填入，头像用名称首字。
    await tester.tap(find.byTooltip('邀请成员到本桌'));
    await pumpFor(const Duration(milliseconds: 800));
    await tester.tap(find.text('新建角色'));
    await pumpFor(const Duration(milliseconds: 600));
    await tester.enterText(find.widgetWithText(TextField, '例如：后端审阅员'), '安全审阅员');
    await pumpFor(const Duration(milliseconds: 300));
    await tester.tap(find.text('创建并邀请'));
    await pumpFor(const Duration(milliseconds: 1200));
    final created = app.room!.memberIds.where((id) => app.nameOf(id) == '安全审阅员');
    expect(created, hasLength(1));
    expect(app.member(created.single)!.value.model, isNotEmpty);
    expect(find.text('安全审阅员'), findsWidgets);

    await app.disconnect();
    await pumpFor(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(const Duration(milliseconds: 300));
  });
}
