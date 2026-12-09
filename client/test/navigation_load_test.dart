import 'dart:async';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/shell/page_stack.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _room = Room(id: 'r', projectId: 'p', name: '测试', memberIds: ['sol']);
const _prefs = RoomViewPrefs(authorFilter: ['sol'], showEvents: false);

class _Host extends MockBackend {
  final entered = Completer<void>();
  final snapshot = Completer<RoomSnapshot>();
  final reads = <Completer<OrchestratorRun>>[];
  final logPage = Completer<RunLogsPage>();
  int views = 0;
  int rounds = 0;
  int closes = 0;
  @override
  bool get isDemo => false;
  @override
  Future<HostInfo> connect({void Function(ConnectStep)? onStep}) async =>
      const HostInfo(name: 'host', version: '1.3.1');
  @override
  Future<HostCapabilities> capabilities() async => const HostCapabilities(features: {'rooms.view', 'messages.rounds'});
  @override
  Future<RoomSnapshot> loadRoom(String roomId, {bool bounded = false}) {
    if (!entered.isCompleted) entered.complete();
    return snapshot.future;
  }

  @override
  Future<RoomViewPrefs> getRoomView(String roomId) async {
    views++;
    return _prefs;
  }

  @override
  Future<RoundsPage> listRounds(String roomId, {String? before, int limit = 30}) async {
    rounds++;
    return const RoundsPage();
  }

  @override
  Future<OrchestratorRun> getRun(String roomId, String runId) {
    final read = Completer<OrchestratorRun>();
    reads.add(read);
    return read.future;
  }

  @override
  Future<RunLogsPage> listRunLogs(String roomId, String runId, {int limit = 100, int? beforeSeq, String? kind}) =>
      logPage.future;

  @override
  Future<void> close() {
    closes++;
    return super.close();
  }
}

void main() {
  for (final combined in [true, false]) {
    test('圆桌首屏复用快照并兼容旧主机 combined=$combined', () async {
      final host = _Host();
      final room = RoomController(roomId: 'r', backend: host, capabilities: await host.capabilities());
      addTearDown(room.dispose);
      addTearDown(host.close);
      final first = room.open();
      expect(room.open(), same(first));
      host.snapshot.complete(
        RoomSnapshot(
          room: _room,
          messages: const [],
          view: combined ? _prefs : null,
          roundsPage: combined ? const RoundsPage() : null,
        ),
      );
      await first;
      await Future<void>.delayed(Duration.zero);
      expect((host.views, host.rounds), combined ? (0, 0) : (1, 1));
      expect(room.authorFilter.value, {'sol'});
      expect(room.showEvents.value, false);
    });
  }

  test('首桌同步时断开连接，迟到的旧快照不能打开工作区', () async {
    final app = AppController(AppSettings());
    final host = _Host();
    addTearDown(app.dispose);
    var shown = false;
    final connection = app.connect(
      host,
      beforeEnteringWorkspace: () async {
        shown = true;
      },
    );
    await host.entered.future;
    await app.disconnect();
    await connection;
    host.snapshot.complete(const RoomSnapshot(room: _room, messages: []));
    await Future<void>.delayed(Duration.zero);
    expect(app.phase, ConnectionPhase.disconnected);
    expect(app.roomController, isNull);
    expect(shown, isFalse);
    expect(host.closes, 1);
  });

  test('同一派单版本的实时事件共享请求，等待读取时到达的新版本得到补读', () async {
    final host = _Host();
    final room = RoomController(roomId: 'r', backend: host)..loading = false;
    addTearDown(room.dispose);
    addTearDown(host.close);
    void signal(int revision) => room.apply(RunUpdatedEvent(roomId: 'r', runId: 'job', revision: revision));
    OrchestratorRun doc(int rev) => OrchestratorRun(
      id: 'job',
      roomId: 'r',
      title: '派单',
      state: RunState.running,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      revision: rev,
    );
    for (var n = 0; n < 8; n++) {
      signal(2);
    }
    final waiting = room.refreshRun('job');
    expect(host.reads, hasLength(1));
    signal(3);
    host.reads.first.complete(doc(2));
    await Future<void>.delayed(Duration.zero);
    expect(host.reads, hasLength(2));
    host.reads.last.complete(doc(3));
    expect((await waiting)?.revision, 3);
    signal(2);
    signal(3);
    expect(host.reads, hasLength(2));
  });

  test('历史记录返回时保留正在读取期间收到的实时记录，按序去重', () async {
    final host = _Host();
    final room = RoomController(roomId: 'r', backend: host)..loading = false;
    addTearDown(room.dispose);
    addTearDown(host.close);
    RunLogEntry log(int seq) => RunLogEntry(seq: seq, id: 'l$seq', runId: 'job', at: DateTime.utc(2026),
        actor: 'user', kind: 'note', title: '进度');
    final read = room.refreshRunLogs('job');
    for (final seq in [4, 3, 4]) {
      room.apply(RunLogAppendedEvent(roomId: 'r', runId: 'job', entry: log(seq)));
    }
    host.logPage.complete(RunLogsPage(logs: [log(1), log(2), log(3)]));
    await read;
    expect(room.runLogs['job']!.map((entry) => entry.seq), [1, 2, 3, 4]);
  });

  testWidgets('返回已访问的页面保留输入与控件状态，覆盖的页面不参与交互', (tester) async {
    final pages = ValueNotifier<List<Object>>(['rooms']);
    addTearDown(pages.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Material(
          child: ValueListenableBuilder(
            valueListenable: pages,
            builder: (context, stack, _) => PageStack(
              pages: stack,
              onPop: () => pages.value = ['rooms'],
              builder: (_, page) => page == 'rooms' ? const TextField() : const Text('协作面板'),
            ),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), '保留草稿');
    pages.value = ['rooms', 'context'];
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    pages.value = ['rooms'];
    await tester.pumpAndSettle();
    expect(find.text('保留草稿'), findsOneWidget);
  });
}
