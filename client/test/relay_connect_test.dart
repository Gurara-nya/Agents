import 'dart:convert';

import 'package:agents_client/core/sha256.dart';
import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/device_tokens.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/data/relay.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/connect/connect_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _fp = '3C:91:5A:0E:D4:72:B8:16:E2:49:0F:A7:5D:C3:88:21:6B:F0:14:9E:37:A2:C5:5B:D8:06:E9:41:7C:B3:2F:90';
const _server = '203.0.113.8';
const _key = 'relay-key-for-tests-0123';

class _Host extends MockBackend {
  _Host({this.fail});
  final BackendException? fail;

  @override
  bool get isDemo => false;
  @override
  Future<HostCapabilities> capabilities() async => const HostCapabilities(localClient: false);
  @override
  Future<HostInfo> connect({void Function(ConnectStep step)? onStep}) async {
    for (final step in ConnectStep.values) {
      onStep?.call(step);
    }
    if (fail != null) throw fail!;
    return const HostInfo(name: 'DESKTOP-1', version: '1.10.0');
  }
}

class _Relay {
  final calls = <String>[];
  List<RelayHost> hosts = const [
    RelayHost(id: 'aaaaaaaaaaaa', name: '家里台式机', version: '1.10.0', online: true),
    RelayHost(id: 'bbbbbbbbbbbb', name: '公司笔记本', online: false),
  ];

  Future<List<RelayHost>> list({
    required String server,
    required int port,
    required String key,
    required String fingerprint,
  }) async {
    calls.add('$server:$port key=$key pin=$fingerprint');
    if (key != _key) throw const BackendException('转发密钥不对', status: 401, code: 'relay_key');
    if (fingerprint != _fp) throw UntrustedRelayCertificate(_fp, pinned: fingerprint);
    return hosts;
  }
}

Future<void> _pump(WidgetTester t, int ms) async {
  for (var elapsed = 0; elapsed < ms; elapsed += 20) {
    await t.pump(const Duration(milliseconds: 20));
  }
}

String _text(WidgetTester t, String key) => t.widget<TextField>(find.byKey(ValueKey(key))).controller!.text;

void main() {
  setUp(() => DeviceTokens.debugMemory = {});
  tearDown(() => DeviceTokens.debugMemory = null);

  test('SHA-256 与证书指纹写法', () {
    String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    expect(hex(sha256(utf8.encode(''))), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
    expect(hex(sha256(utf8.encode('abc'))), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
    expect(
      hex(sha256(utf8.encode('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'))),
      '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
    );
    expect(
      hex(sha256(List<int>.filled(1000, 0x61))),
      '41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3',
    );
    expect(fingerprintOf(utf8.encode('abc')), startsWith('BA:78:16:BF:'));
  });

  test('经转发的地址、密钥保存键和历史连接', () {
    final url = relayHostUrl(_server, 18900, 'aaaaaaaaaaaa');
    expect(url, 'https://203.0.113.8:18900/h/aaaaaaaaaaaa/');
    expect(parseRelayHostUrl(url), (server: _server, port: 18900, hostId: 'aaaaaaaaaaaa'));
    expect(parseRelayHostUrl('https://203.0.113.8:18900/'), isNull);
    expect(relayHostUrl('2001:db8::1', 18900, 'aaaaaaaaaaaa'), 'https://[2001:db8::1]:18900/h/aaaaaaaaaaaa/');
    expect(relayKeyStorageKey(_server, 18900), 'relaykey:https://203.0.113.8:18900/');
    final entry = SavedConnection(url: url, name: '家里台式机', relayFingerprint: _fp);
    expect(entry.viaRelay, isTrue);
    expect(entry.address, '经 203.0.113.8:18900');
    final back = SavedConnection.fromJson(jsonDecode(jsonEncode(entry.toJson())))!;
    expect(back.relayFingerprint, _fp);
    expect(back.viaRelay, isTrue);
  });

  testWidgets('同一个转发服务器：新连接只填配对码，按新主机的独立地址保存连接', (tester) async {
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final previous = relayHostUrl(_server, 18900, 'aaaaaaaaaaaa');
    DeviceTokens.debugMemory![relayKeyStorageKey(_server, 18900)] = _key;
    final settings = AppSettings()
      ..rememberConnection(url: previous, name: '电脑甲', relayFingerprint: _fp);
    final app = AppController(settings)..trySavedDeviceAtStartup = false;
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    final targets = <ConnectTarget>[];
    await tester.pumpWidget(AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(
          body: ConnectScreen(
            resolveCode: ({required server, required port, required key, required fingerprint, required code}) async {
              expect([server, port, key, fingerprint, code], [_server, 18900, _key, _fp, '012345']);
              return const RelayHost(id: 'bbbbbbbbbbbb', name: '电脑乙', online: true);
            },
            createRemoteBackend: (target) {
              targets.add(target);
              return _Host();
            },
          ),
        ),
      ),
    ));
    await _pump(tester, 360);
    await tester.tap(find.text('新连接'));
    await _pump(tester, 500);
    expect(find.byKey(const ValueKey('connect.relay.key')), findsNothing);
    await tester.enterText(find.byKey(const ValueKey('connect.code')), '012345');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('connect.submit')));
    await _pump(tester, 5000);
    expect(targets.single.url, relayHostUrl(_server, 18900, 'bbbbbbbbbbbb'));
    expect(targets.single.code, '012345');
    expect(targets.single.relayPin, _fp);
    expect(targets.single.relayKey, _key);
    expect(settings.connectionFor(previous)?.name, '电脑甲');
  });

  testWidgets('经转发服务器：查找主机、核对证书、选主机、填配对码连接', (tester) async {
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final relay = _Relay();
    final targets = <ConnectTarget>[];
    final app = AppController(AppSettings())..trySavedDeviceAtStartup = false;
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await tester.pumpWidget(AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: app,
            builder: (_, _) => app.connected
                ? const Text('工作区就绪')
                : ConnectScreen(
                    listRelayHosts: relay.list,
                    createRemoteBackend: (t) {
                      targets.add(t);
                      return _Host();
                    },
                  ),
          ),
        ),
      ),
    ));
    await _pump(tester, 400);
    await tester.tap(find.text('经转发服务器'));
    await _pump(tester, 400);
    expect(_text(tester, 'connect.relay.port'), '18900');
    await tester.enterText(find.byKey(const ValueKey('connect.relay.server')), '$_server:18900');
    await tester.enterText(find.byKey(const ValueKey('connect.relay.key')), _key);
    await _pump(tester, 100);
    expect(_text(tester, 'connect.relay.server'), _server);
    await tester.tap(find.text('查找主机'));
    await _pump(tester, 400);
    expect(find.text('第一次连接这台转发服务器'), findsOneWidget);
    expect(find.text(_fp), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('connect.relay.trust')));
    await _pump(tester, 400);
    expect(relay.calls.last, endsWith('pin=$_fp'));
    expect(find.text('家里台式机'), findsOneWidget);
    expect(find.text('选择主机（1 台在线）'), findsOneWidget);
    expect(DeviceTokens.debugMemory![relayKeyStorageKey(_server, 18900)], _key);

    await tester.tap(find.text('公司笔记本'));
    await _pump(tester, 200);
    expect(find.byKey(const ValueKey('connect.code')), findsNothing, reason: '离线的主机不能选');
    await tester.tap(find.text('家里台式机'));
    await _pump(tester, 300);
    await tester.enterText(find.byKey(const ValueKey('connect.code')), '123456');
    await tester.tap(find.byKey(const ValueKey('connect.submit')));
    await _pump(tester, 5000);
    expect(targets, hasLength(1));
    expect(targets.single.url, 'https://203.0.113.8:18900/h/aaaaaaaaaaaa/');
    expect(targets.single.code, '123456');
    expect(targets.single.label, '家里台式机');
    expect(targets.single.relayKey, _key);
    expect(targets.single.relayPin, _fp);
    expect(find.text('工作区就绪'), findsOneWidget);
  });

  testWidgets('历史里的经转发连接：一键登录带上密钥和指纹；密钥不对时回到转发表单', (tester) async {
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final url = relayHostUrl(_server, 18900, 'aaaaaaaaaaaa');
    DeviceTokens.debugMemory = {url: 'device-token', relayKeyStorageKey(_server, 18900): _key};
    final settings = AppSettings()
      ..connections = [SavedConnection(url: url, name: '家里台式机', relayFingerprint: _fp)]
      ..serverUrl = url;
    final app = AppController(settings)..trySavedDeviceAtStartup = false;
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    final targets = <ConnectTarget>[];
    var fail = const BackendException('转发密钥不对：在客户端里重新填写转发服务器的密钥', status: 401, code: 'relay_key');
    await tester.pumpWidget(AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: app,
            builder: (_, _) => app.connected
                ? const Text('工作区就绪')
                : ConnectScreen(
                    listRelayHosts: _Relay().list,
                    createRemoteBackend: (t) {
                      targets.add(t);
                      return _Host(fail: targets.length == 1 ? fail : null);
                    },
                  ),
          ),
        ),
      ),
    ));
    await _pump(tester, 400);
    expect(find.text('经 203.0.113.8:18900'), findsOneWidget);
    await tester.tap(find.text('家里台式机'));
    await _pump(tester, 1500);
    expect(targets.single.relayKey, _key);
    expect(targets.single.relayPin, _fp);
    expect(targets.single.code, '');
    expect(find.textContaining('转发密钥不对'), findsOneWidget);
    expect(_text(tester, 'connect.relay.server'), _server);
    expect(DeviceTokens.debugMemory![url], 'device-token', reason: '转发密钥错误不能清掉设备令牌');

    fail = const BackendException('unused');
    await tester.tap(find.text('家里台式机').first);
    await _pump(tester, 5000);
    expect(targets, hasLength(2));
    expect(find.text('工作区就绪'), findsOneWidget);
  });
}
