import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/events.dart';
import 'package:agents_client/data/local_cache.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/data/remote_backend.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/room_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/state/turn_process.dart';
import 'package:flutter_test/flutter_test.dart';

Json _message(String id, String body, {int revision = 1}) => {
      'id': id,
      'roomId': 'r1',
      'authorId': 'sol',
      'createdAt': '2026-12-01T08:00:0${id.codeUnitAt(id.length - 1) % 10}Z',
      'updatedAt': '2026-12-01T08:00:00Z',
      'body': body,
      'state': 'done',
      'revision': revision,
    };

Json _snapshot(int cursor, List<Json> messages) => {
      'cursor': cursor,
      'room': {'id': 'r1', 'name': '圆桌', 'projectId': 'p1', 'memberIds': ['sol']},
      'messages': messages,
    };

/// 最小的“主机”：按路径回放 JSON，并支持内容摘要和 304。
class _FakeHost {
  late final HttpServer server;
  final requests = <HttpRequest>[];
  final ifHashes = <String?>[];
  final Map<String, Json Function()> routes = {};
  int cursor = 5;

  String get base => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    listenRoutes();
  }

  void listenRoutes() {
    server.listen((req) async {
      requests.add(req);
      ifHashes.add(req.headers.value('x-if-content-hash'));
      final route = routes[req.uri.path];
      if (route == null) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      final body = route();
      final rest = Map.of(body)..remove('cursor');
      final hash = '${jsonEncode(rest).hashCode}';
      req.response.headers.set('X-Content-Hash', hash);
      if (body.containsKey('cursor')) req.response.headers.set('X-Cursor', '$cursor');
      if (req.headers.value('x-if-content-hash') == hash) {
        req.response.statusCode = 304;
      } else {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({...body, if (body.containsKey('cursor')) 'cursor': cursor}));
      }
      await req.response.close();
    });
  }
}

/// 缓存在后台写入：等这个圆桌落盘（CI 的磁盘可能慢）。
Future<void> _cached(RemoteBackend b, String roomId) async {
  for (var i = 0; i < 100 && await b.cachedRoom(roomId) == null; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('agents-cache-test-');
    LocalCache.debugRoot = root;
  });

  tearDown(() async {
    LocalCache.debugRoot = null;
    // 缓存写入在后台进行：稍等再删临时目录。
    for (var i = 0; i < 20 && root.existsSync(); i++) {
      try {
        root.deleteSync(recursive: true);
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  group('LocalCache', () {
    test('按主机分开保存，读回正文和摘要；删除主机时整个目录删掉', () async {
      final a = LocalCache.forHost('https://a.example/')!;
      final b = LocalCache.forHost('https://b.example/')!;
      await a.write('api/v1/rooms/r1', utf8.encode('{"x":1}'), hash: 'h1');
      await b.write('api/v1/rooms/r1', utf8.encode('{"x":2}'));
      final hit = await a.read('api/v1/rooms/r1');
      expect(utf8.decode(hit!.body), '{"x":1}');
      expect(hit.hash, 'h1');
      expect((await b.read('api/v1/rooms/r1'))!.hash, isNull);
      expect(await a.read('api/v1/rooms/r2'), isNull);
      await LocalCache.forgetHost('https://a.example/');
      expect(await a.read('api/v1/rooms/r1'), isNull);
      expect(utf8.decode((await b.read('api/v1/rooms/r1'))!.body), '{"x":2}');
      expect(await LocalCache.totalBytes(), greaterThan(0));
      await LocalCache.clearAll();
      expect(await LocalCache.totalBytes(), 0);
    });

    test('超过上限时先删最久没用过的条目', () async {
      final cache = LocalCache.forHost('https://a.example/')!;
      for (var i = 0; i < 6; i++) {
        await cache.write('k$i', List.filled(1000, i));
        await File(root.listSync(recursive: true).whereType<File>().last.path).exists();
      }
      // 让 k0 最旧、k5 最新（文件时间精度不够时手动设置）。
      final files = root.listSync(recursive: true).whereType<File>().toList();
      final now = DateTime.now();
      for (var i = 0; i < 6; i++) {
        final entry = await cache.read('k$i');
        expect(entry, isNotNull);
      }
      for (final f in files) {
        final bytes = f.readAsBytesSync();
        final index = bytes.last; // 正文每个字节都是 i
        f.setLastModifiedSync(now.subtract(Duration(minutes: 10 - index)));
      }
      await LocalCache.trim(limit: 4200);
      expect(await cache.read('k0'), isNull);
      expect(await cache.read('k1'), isNull);
      expect(await cache.read('k5'), isNotNull);
      expect(await LocalCache.totalBytes(), lessThanOrEqualTo(4200));
    });

    test('坏掉的条目当作没有', () async {
      final cache = LocalCache.forHost('https://a.example/')!;
      await cache.write('k', [1, 2, 3]);
      final file = root.listSync(recursive: true).whereType<File>().single;
      file.writeAsBytesSync([9, 9, 9]);
      expect(await cache.read('k'), isNull);
    });
  });

  group('RemoteBackend 缓存', () {
    late _FakeHost host;

    setUp(() async {
      host = _FakeHost();
      await host.start();
    });

    tearDown(() => host.server.close(force: true));

    test('带着摘要去问，主机回 304 时用本机那份并采用新游标；不联网也能先读到', () async {
      host.routes['/api/v1/rooms/r1'] = () => _snapshot(5, [_message('m1', '你好')]);
      final b = RemoteBackend(baseUrl: host.base, deviceName: 'test', token: 't');
      final first = await b.loadRoom('r1');
      expect(first.cursor, 5);
      expect(host.ifHashes.single, isNull);
      await _cached(b, 'r1');

      host.cursor = 9; // 别的圆桌有事件：游标变了，这个圆桌没变
      final again = await b.loadRoom('r1');
      expect(host.ifHashes.last, isNotNull);
      expect(again.cursor, 9);
      expect(again.messages.single.body, '你好');

      final count = host.requests.length;
      final peeked = await b.cachedRoom('r1');
      expect(peeked!.messages.single.body, '你好');
      expect(host.requests.length, count);

      host.routes['/api/v1/rooms/r1'] = () => _snapshot(5, [_message('m1', '你好'), _message('m2', '新消息')]);
      final changed = await b.loadRoom('r1');
      expect(changed.messages.map((m) => m.body), ['你好', '新消息']);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await b.close();
    });

    test('主机拒绝这台设备（401）时删掉这台主机的缓存', () async {
      host.routes['/api/v1/rooms/r1'] = () => _snapshot(5, [_message('m1', '你好')]);
      final b = RemoteBackend(baseUrl: host.base, deviceName: 'test', token: 't');
      await b.loadRoom('r1');
      await _cached(b, 'r1');
      expect(await b.cachedRoom('r1'), isNotNull);
      host.routes.clear();
      final port = host.server.port;
      await host.server.close(force: true);
      final denied = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
      denied.listen((req) async {
        req.response.statusCode = 401;
        req.response.write('{"error":"设备需要配对","code":"unauthorized"}');
        await req.response.close();
      });
      await expectLater(b.loadRoom('r1'), throwsA(isA<BackendException>()));
      expect(await b.cachedRoom('r1'), isNull);
      await denied.close(force: true);
      await b.close();
    });
  });

  group('离线查看', () {
    Json boot(int cursor) => {
          'cursor': cursor,
          'projects': [
            {
              'id': 'p1',
              'name': '项目',
              'path': 'C:/p1',
              'rooms': [
                {'id': 'r1', 'name': '圆桌', 'projectId': 'p1', 'memberIds': ['sol']},
              ],
            },
          ],
          'members': [
            {'id': 'sol', 'name': 'Sol', 'vendor': 'openai', 'model': 'gpt'},
          ],
          'approvals': [],
          'host': {'protocol': 1, 'name': '家里的电脑', 'version': '1.12.0'},
          'capabilities': {'features': <String>[]},
        };

    test('连不上时用本机缓存进入工作区，写操作直接报连不上；主机回来后自动恢复', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      // 测试绑定默认把所有 HTTP 请求都回 400；这里要连真正的本机假主机。
      HttpOverrides.global = null;
      final host = _FakeHost();
      await host.start();
      final port = host.server.port;
      final base = host.base;
      host.routes['/api/v1/bootstrap'] = () => boot(5);
      host.routes['/api/v1/rooms/r1'] = () => _snapshot(5, [_message('m1', '缓存里的消息')]);

      // 先在线用一次：群列表和圆桌都进了本机缓存。
      final first = RemoteBackend(baseUrl: host.base, deviceName: 'test', token: 't');
      await first.connect();
      await first.loadRoom('r1');
      // 缓存在后台写入：等两条都落盘（CI 的磁盘可能慢）。
      final cache = LocalCache.forHost(RemoteBackend.normalize(base).toString())!;
      for (var i = 0; i < 100; i++) {
        if (await cache.read('api/v1/bootstrap') != null && await first.cachedRoom('r1') != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await first.close();
      await host.server.close(force: true);

      // 没有缓存的主机：进不了离线查看。
      final unknown = RemoteBackend(baseUrl: 'http://127.0.0.1:9', deviceName: 'test', token: 't');
      expect(await unknown.connectOffline(), isNull);
      await unknown.close();

      final app = AppController(AppSettings());
      final backend = RemoteBackend(baseUrl: base, deviceName: 'test', token: 't');
      expect(await app.connectOffline(backend), isTrue);
      expect(app.connected, isTrue);
      expect(app.offline.value, isTrue);
      expect(app.host?.name, '家里的电脑');
      expect(app.room?.name, '圆桌');
      await app.roomController!.open();
      expect(app.roomController!.newest(0).value.body, '缓存里的消息');
      await expectLater(
        backend.markRead('r1'),
        throwsA(isA<BackendException>().having((e) => e.unreachable, 'unreachable', isTrue)),
      );

      // 主机还没回来：重试失败，仍是离线查看。
      expect(await app.reconnectNow(), isFalse);
      expect(app.offline.value, isTrue);

      final back = _FakeHost();
      back.server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
      back.listenRoutes();
      back.routes['/api/v1/bootstrap'] = () => boot(9);
      back.routes['/api/v1/rooms/r1'] = () => _snapshot(9, [_message('m1', '缓存里的消息'), _message('m2', '刚到的消息')]);
      expect(await app.reconnectNow(), isTrue);
      expect(app.offline.value, isFalse);
      expect(backend.offline, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(app.roomController!.count, 2);
      app.dispose();
      await back.server.close(force: true);
    });
  });

  group('先显示本机缓存', () {
    test('打开圆桌时先显示缓存，主机的快照到了再换上，没变的消息不重建', () async {
      final backend = _CachedRoomBackend();
      final room = RoomController(roomId: 'r1', backend: backend);
      final opened = room.open();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(room.hasSnapshot, isTrue);
      expect(room.loading, isTrue);
      expect(room.showingCache, isTrue);
      expect(room.count, 1);
      final cachedNotifier = room.newest(0);

      backend.fresh.complete(RoomSnapshot.fromJson(_snapshot(12, [_message('m1', '旧的'), _message('m2', '新的')])));
      await opened;
      expect(room.loading, isFalse);
      expect(room.showingCache, isFalse);
      expect(room.count, 2);
      // 没变的消息沿用同一个通知器（界面不重建）。
      expect(identical(room.newest(1), cachedNotifier), isTrue);
      room.dispose();
    });
  });

  group('过程卡片', () {
    test('持续推送不中断刷新，公开长文续读，等长改写替换旧内容', () async {
      final host = _StreamingTextHost();
      final process = TurnProcess(
        backend: host, roomId: 'r1', turnKey: 't1',
        capabilities: const HostCapabilities(features: {'turns.detailGeneration'}),
      );
      addTearDown(host.close);
      addTearDown(process.dispose);
      await process.ensureSteps();
      expect(process.textOf('note'), '中文🎯');
      expect(identical(process.timeline, process.timeline), isTrue);
      host.body += '进度';
      for (var i = 0; i < 5; i++) {
        process.onUpdated(ProcessUpdated(roomId: 'r1', turnKey: 't1', revision: 2 + i,
          changed: const [{'stepId': 'note'}]));
        await Future<void>.delayed(const Duration(milliseconds: 65));
      }
      expect(process.textOf('note'), '中文🎯进度');
      expect(host.reads, [0, 3]);
      host.body = '新的🎯内容';
      host.generation++;
      process.onUpdated(const ProcessUpdated(roomId: 'r1', turnKey: 't1', revision: 10,
        changed: [{'stepId': 'note'}]));
      await Future<void>.delayed(const Duration(milliseconds: 380));
      expect(process.textOf('note'), host.body);
      expect(host.reads, [0, 3, 0]);
    });

    test('已结束且版本对得上的回合直接用本机缓存，不再请求主机', () async {
      final backend = _ProcessBackend(live: false);
      final p = TurnProcess(backend: backend, roomId: 'r1', turnKey: 't1', initialSummary: _summary(7, 'done'));
      backend.cachedPanel = _panel(7, live: false);
      await p.ensurePanel();
      expect(p.panel, isNotNull);
      expect(backend.panelCalls, 0);
      p.dispose();
    });

    test('缓存的版本落后时照常向主机读取', () async {
      final backend = _ProcessBackend(live: false);
      final p = TurnProcess(backend: backend, roomId: 'r1', turnKey: 't1', initialSummary: _summary(9, 'done'));
      backend.cachedPanel = _panel(7, live: false);
      await p.ensurePanel();
      expect(backend.panelCalls, 1);
      p.dispose();
    });

    test('进行中的回合只重读从最早变化处开始的步骤', () async {
      final backend = _ProcessBackend(live: true);
      final p = TurnProcess(backend: backend, roomId: 'r1', turnKey: 't1', initialSummary: _summary(1, 'running'));
      await p.ensureSteps();
      expect(p.steps.length, 3);
      expect(backend.stepOffsets, [0]);

      backend.steps = [...backend.steps.take(2), _step('s2', 'done'), _step('s3', 'running')];
      p.onUpdated(ProcessUpdated(roomId: 'r1', turnKey: 't1', revision: 2, changed: [
        {'stepId': 's2', 'status': 'done'},
        {'stepId': 's3', 'status': 'running'},
      ]));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(backend.stepOffsets.last, 2);
      expect(p.steps.map((s) => s.id), ['s0', 's1', 's2', 's3']);
      expect(p.steps[2].status, StepStatus.done);

      // 回合结束：整份重读一次。
      backend.live = false;
      backend.steps = [for (final s in backend.steps) _step(s.id, 'done')];
      p.onUpdated(ProcessUpdated(roomId: 'r1', turnKey: 't1', revision: 3, changed: [
        {'stepId': 's3', 'status': 'done'},
      ]));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(backend.stepOffsets.last, 0);
      expect(p.steps.every((s) => s.status == StepStatus.done), isTrue);
      p.dispose();
    });
  });
}

ProcessSummary _summary(int revision, String state) => ProcessSummary.fromJson({'state': state, 'revision': revision});

ProcessPanel _panel(int revision, {required bool live}) => ProcessPanel.fromJson({
      'turnKey': 't1',
      'roomId': 'r1',
      'state': live ? 'running' : 'done',
      'revision': revision,
      'view': {'collapsed': true},
    });

ProcessStep _step(String id, String status) =>
    ProcessStep.fromJson({'id': id, 'group': 'tools', 'kind': 'tool', 'title': id, 'status': status});

class _CachedRoomBackend extends MockBackend {
  final fresh = Completer<RoomSnapshot>();

  @override
  Future<RoomSnapshot?> cachedRoom(String roomId, {bool bounded = false}) async =>
      RoomSnapshot.fromJson(_snapshot(3, [_message('m1', '旧的')]));

  @override
  Future<RoomSnapshot> loadRoom(String roomId, {bool bounded = false}) => fresh.future;
}

class _StreamingTextHost extends _ProcessBackend {
  _StreamingTextHost() : super(live: true);
  String body = '中文🎯';
  int generation = 1;
  final reads = <int>[];
  ProcessStep get note => ProcessStep.fromJson({
    'id': 'note', 'group': 'progress', 'kind': 'summary', 'status': 'running',
    'hasText': true, 'preview': body[0], 'textGeneration': generation, 'detailLength': body.runes.length,
  });

  @override
  Future<ProcessPanel> processPanel(String roomId, String turnKey) {
    steps = [note];
    return super.processPanel(roomId, turnKey);
  }

  @override
  Future<ProcessDetail> processDetail(String roomId, String turnKey, String stepId, {
    int offset = 0, int limit = 4096, int? generation, int? tail,
  }) async {
    reads.add(offset);
    return ProcessDetail(step: note, text: String.fromCharCodes(body.runes.skip(offset)),
      offset: offset, total: body.runes.length, textGeneration: this.generation);
  }
}

class _ProcessBackend extends MockBackend {
  _ProcessBackend({required this.live});

  bool live;
  ProcessPanel? cachedPanel;
  int panelCalls = 0;
  final stepOffsets = <int>[];
  int _revision = 1;
  List<ProcessStep> steps = [_step('s0', 'done'), _step('s1', 'done'), _step('s2', 'running')];

  @override
  Future<ProcessPanel?> cachedProcessPanel(String roomId, String turnKey) async => cachedPanel;

  @override
  Future<ProcessPanel> processPanel(String roomId, String turnKey) async {
    panelCalls++;
    return _panel(_revision++, live: live);
  }

  @override
  Future<ProcessStepPage> processSteps(
    String roomId,
    String turnKey, {
    String? group,
    int offset = 0,
    int limit = 200,
    String? fileFormat,
  }) async {
    stepOffsets.add(offset);
    final items = steps.skip(offset).take(limit).toList();
    return ProcessStepPage(items: items, total: steps.length, offset: offset);
  }
}
