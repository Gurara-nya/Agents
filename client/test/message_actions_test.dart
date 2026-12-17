import 'dart:io';

import 'package:agents_client/app.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/composer_draft.dart';
import 'package:agents_client/state/prefs_store.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/composer.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

class _FastHost extends MockBackend {
  @override
  Future<HostInfo> connect({void Function(ConnectStep step)? onStep}) async =>
      const HostInfo(name: 'local', version: 'test');
}

void main() {
  test('投递开始时移除撤回入口，普通流式更新不刷新队列', () async {
    final host = MockBackend();
    final room = RoomController(roomId: 'r', backend: host)..loading = false;
    addTearDown(host.close);
    addTearDown(room.dispose);
    var renders = 0;
    room.queue.addListener(() => renders++);
    final source = Message.fromJson({
      'id': 'q',
      'roomId': 'r',
      'authorId': userId,
      'meta': {'mode': 'direct'},
      'deliveryRecords': {
        'astra': {'state': 'queued'},
      },
    });
    room.apply(MessageCreated(source));
    expect(room.queuedMessages.single.id, 'q');
    room.apply(MessageCreated(Message(id: 'a', roomId: 'r', authorId: 'sol', createdAt: DateTime(2026))));
    for (var i = 0; i < 50; i++) {
      room.apply(MessagePatched(roomId: 'r', messageId: 'a', revision: i + 2, thinkingSeconds: i));
    }
    expect(renders, 1);
    room.apply(
      const MessagePatched(
        roomId: 'r',
        messageId: 'q',
        revision: 2,
        deliveryRecords: {'astra': DeliveryRecord(state: 'running')},
      ),
    );
    expect(room.byId('q')!.value.deliveries['astra'], DeliveryState.working);
    expect(room.queuedMessages, isEmpty);
    expect(renders, 2);
    room.apply(MessageCreated(source));
    expect(room.queuedMessages, isEmpty);
  });

  test('发送确认只清理已经发出的内容，保留后续草稿与新附件', () {
    final draft = ComposerDraft()
      ..edit = const TextEditingValue(text: '原文')
      ..beginSend();
    draft.edit = const TextEditingValue(text: '又补充了一句');
    for (final id in ['old', 'new']) {
      draft.attachments.add(DraftAttachment(localId: id, name: id, size: 8, uploading: false, attachmentId: id));
    }
    draft.finishSend(confirmed: true, text: '原文', sentIds: ['old']);
    expect(draft.edit.text, '又补充了一句');
    expect(draft.attachments.single.name, 'new');
    expect(draft.sending, isFalse);
    draft.dispose();
  });

  test('重启恢复上次的项目和圆桌，失效的圆桌回退，主机互相隔离', () async {
    final dir = await Directory.systemTemp.createTemp('agents-prefs-');
    addTearDown(() => dir.delete(recursive: true));
    final path = File('${dir.path}/prefs.json');
    Future<AppController> open() async {
      final settings = AppSettings(store: PrefsStore(file: path));
      final controller = AppController(settings);
      await controller.connect(_FastHost());
      await controller.roomController?.open();
      return controller;
    }

    Future<void> close(AppController app) async {
      await app.settings.flush();
      await app.disconnect();
      app.dispose();
      app.settings.dispose();
    }

    var app = await open();
    await app.selectRoom('r-resume');
    app.selectProject('p-bench');
    app.settings.rememberWorkspace('another-host', 'p-sync', 'r-release');
    await close(app);
    app = await open();
    expect((app.projectId, app.roomId), ('p-bench', 'r-bridge'));
    app.selectProject('p-sync');
    expect(app.roomId, 'r-resume');
    app.settings.rememberWorkspace('demo', 'p-sync', 'outdated');
    await close(app);
    app = await open();
    expect((app.projectId, app.roomId), ('p-sync', 'r-retry'));
    expect(app.settings.lastRoom('another-host', 'p-sync'), 'r-release');
    await close(app);
  });

  test('删除事件清空引用，迟到的回执不能复活旧内容或合并相邻轮次', () async {
    final backend = MockBackend();
    final room = RoomController(roomId: 'r', backend: backend)..loading = false;
    addTearDown(backend.close);
    addTearDown(room.dispose);
    Message m(String id, String root) => Message(
      id: id,
      roomId: 'r',
      roundId: root,
      authorId: id == root ? userId : 'astra',
      createdAt: DateTime.utc(2026),
      body: id,
    );
    for (final item in [m('a', 'a'), m('b', 'b'), m('c', 'b')]) {
      room.apply(MessageCreated(item));
    }
    room.replyTo.value = room.byId('b')!.value;
    room.apply(
      BackendEvent.fromJson({
        'type': 'message.updated',
        'data': {
          'roomId': 'r',
          'messageId': 'b',
          'revision': 2,
          'patch': {
            'body': '',
            'meta': {'removed': 'deleted'},
          },
        },
      })!,
    );
    room.apply(MessageCreated(m('b', 'b')));
    expect(room.replyTo.value, isNull);
    expect(room.byId('b'), isNull);
    expect(room.rounds.map((r) => r.id), ['a', 'b']);
    expect(room.rounds.last.root, isNull);
    expect(room.rounds.last.items.single.value.id, 'c');
  });

  Future<void> pump(WidgetTester tester, int ms) async {
    for (int i = 0; i < ms; i += 50) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<AppController> demo(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 920);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const AgentsApp(demo: true));
    await waitForWorkspace(tester);
    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
    final defer = find.byTooltip('稍后处理');
    if (defer.evaluate().isNotEmpty) await tester.tap(defer.first);
    app.selectRoom('r-resume');
    await pump(tester, 950);
    return app;
  }

  Future<void> finish(WidgetTester tester, AppController app) async {
    await app.disconnect();
    await pump(tester, 1200);
    await tester.pumpWidget(const SizedBox.shrink());
    await pump(tester, 500);
  }

  testWidgets('手机恢复上次圆桌并直接进入聊天，使用保存的主题和布局', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettings()
      ..themeMode = ThemeMode.light
      ..chatLayout = ChatLayout.flow
      ..rememberWorkspace('demo', 'p-sync', 'r-resume');
    await tester.pumpWidget(AgentsApp(demo: true, initialSettings: settings));
    await waitForWorkspace(tester);
    await pump(tester, 750);
    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
    expect(app.roomId, 'r-resume');
    expect(find.byType(Composer).hitTestable(), findsOneWidget);
    expect(app.layoutForRoom('r-resume'), ChatLayout.flow);
    expect(app.settings.themeMode, ThemeMode.light);
    await finish(tester, app);
  });

  testWidgets('跨项目切换超过房间缓存上限后恢复各自草稿和选择范围', (tester) async {
    final app = await demo(tester);
    final input = find.descendant(of: find.byType(Composer), matching: find.byType(TextField)).last;
    await tester.enterText(input, '保留第一份草稿');
    tester.widget<TextField>(input).controller!.selection = const TextSelection(baseOffset: 2, extentOffset: 5);
    for (final id in ['r-retry', 'r-release', 'r-bridge']) {
      app.selectRoom(id, syncProject: true);
      await pump(tester, 700);
      expect(tester.widget<TextField>(input).controller!.text, isEmpty);
      await tester.enterText(input, '另一个圆桌 $id');
    }
    app.selectRoom('r-resume', syncProject: true);
    await pump(tester, 750);
    final restored = tester.widget<TextField>(input).controller!;
    expect(restored.text, '保留第一份草稿');
    expect(restored.selection, const TextSelection(baseOffset: 2, extentOffset: 5));
    await finish(tester, app);
  });

  testWidgets('空闲隐藏全停，忙时可切换排队和定向插话，撤回不停止当前回复', (tester) async {
    final app = await demo(tester);
    final room = app.roomController!;
    final stop = find.byKey(const ValueKey('stop-room-work'));
    final picker = find.byKey(const ValueKey('delivery-picker'));
    final input = find.descendant(of: find.byType(Composer), matching: find.byType(TextField)).last;
    Future<void> send(String text) async {
      await tester.enterText(input, text);
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await pump(tester, 150);
    }

    expect(stop, findsNothing);
    await send('开始一轮测试');
    await pump(tester, 400);
    expect(stop, findsOneWidget);
    final live = room.newest(0).value;
    expect(live.isStreaming, isTrue);
    await send('下一轮排队');
    final queued = room.newest(0).value;
    expect(queued.canRecall, isTrue);
    final recall = find.byKey(ValueKey('quick-recall-${queued.id}'));
    await pump(tester, 300);
    expect(recall.hitTestable(), findsOneWidget);
    await tester.tap(recall);
    await pump(tester, 350);
    expect(room.byId(queued.id), isNull);
    expect(room.byId(live.id)!.value.isStreaming, isTrue);
    await tester.tap(picker);
    await pump(tester, 400);
    await tester.tap(find.text('插话给 Astra'));
    await pump(tester, 400);
    await send('补充到当前回合');
    final inserted = room.newest(0).value;
    expect(inserted.meta['type'], 'userSteer');
    expect(inserted.replyToId, live.id);
    expect(find.descendant(of: picker, matching: find.text('排队')), findsOneWidget);
    await tester.tap(stop);
    await pump(tester, 2200);
    expect(stop, findsNothing);
    expect(room.byId(queued.id), isNull);
    await finish(tester, app);
  });

  testWidgets('单条删除须确认，取消保留原文，删除提问不删除答复', (tester) async {
    final app = await demo(tester);
    final room = app.roomController!;
    final delete = find.byKey(const ValueKey('delete-rs1'));
    await Scrollable.ensureVisible(tester.element(delete), alignment: .5);
    await tester.pump();
    await tester.tap(delete);
    await pump(tester, 450);
    await tester.tap(find.text('取消').last);
    await pump(tester, 450);
    expect(room.byId('rs1'), isNotNull);
    await tester.tap(delete);
    await pump(tester, 450);
    await tester.tap(find.text('删除'));
    await pump(tester, 450);
    expect(room.byId('rs1'), isNull);
    expect(room.byId('rs2'), isNotNull);
    await room.removeMessage('rs2', recall: false);
    await pump(tester, 350);
    expect(room.byId('rs2'), isNull);
    expect(room.byId('rs3'), isNotNull);
    await finish(tester, app);
  });
}
