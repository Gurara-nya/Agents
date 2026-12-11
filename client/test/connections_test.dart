import 'dart:convert';
import 'dart:io';

import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/device_tokens.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/data/remote_backend.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/connections.dart';
import 'package:agents_client/state/prefs_store.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/connect/connect_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 不走网络的主机：可以让连接失败（例如令牌失效的 401）。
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

typedef _Call = (String url, String code, String? label);

Future<void> _pump(WidgetTester t, int ms) async {
  for (var elapsed = 0; elapsed < ms; elapsed += 20) {
    await t.pump(const Duration(milliseconds: 20));
  }
}

AppController _app(List<SavedConnection> saved) {
  final settings = AppSettings()
    ..connections = saved
    ..serverUrl = saved.isEmpty ? 'http://127.0.0.1:18820/' : saved.first.url;
  return AppController(settings)..trySavedDeviceAtStartup = false;
}

Widget _wrap(AppController app, List<_Call> calls, {BackendException? fail}) => AppScope(
      controller: app,
      child: MaterialApp(
        theme: buildTheme(AppColors.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: app,
            builder: (_, _) => app.connected
                ? const Text('工作区就绪')
                : ConnectScreen(
                    createRemoteBackend: (target) {
                      calls.add((target.url, target.code, target.label));
                      return _Host(fail: fail);
                    },
                  ),
          ),
        ),
      ),
    );

String _text(WidgetTester t, String key) => t.widget<TextField>(find.byKey(ValueKey(key))).controller!.text;

void main() {
  setUp(() => DeviceTokens.debugMemory = {});
  tearDown(() => DeviceTokens.debugMemory = null);

  test('对话选择和交流开关按主机与圆桌保存，空选也能恢复', () async {
    final dir = await Directory.systemTemp.createTemp('agents-recipient-prefs');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}${Platform.pathSeparator}prefs.json');
    final settings = AppSettings(store: PrefsStore(file: file, enabled: true));
    addTearDown(settings.dispose);
    settings.rememberChatRecipients('host1/room', ['sol', 'carbon']);
    settings.setChatMemberCalls('host1/room', false);
    settings.rememberChatRecipients('host2/room', []);
    await settings.flush();
    final reopened = AppSettings(store: PrefsStore(file: file, enabled: true));
    addTearDown(reopened.dispose);
    expect(reopened.chatRecipients('host1/room'), ['sol', 'carbon']);
    expect(reopened.allowChatMemberCalls('host1/room'), isFalse);
    expect(reopened.chatRecipients('host2/room'), isEmpty);
    expect(reopened.allowChatMemberCalls('host2/room'), isTrue);
    expect(reopened.chatRecipients('host1/new-room'), isNull);
  });

  test('地址栏：域名、IP、粘贴完整网址和默认端口', () {
    expect(HostAddress.parse('127.0.0.1')!.url(''), 'http://127.0.0.1:18820/');
    expect(HostAddress.parse('localhost')!.defaultPort, 18820);
    expect(HostAddress.parse('agents.example.com')!.url(''), 'https://agents.example.com/');
    expect(HostAddress.parse('agents.example.com')!.url('8443'), 'https://agents.example.com:8443/');
    final pasted = HostAddress.parse('https://Agents.Example.com:8443/base/')!;
    expect(pasted.port, 8443);
    expect(pasted.display, 'agents.example.com/base');
    expect(pasted.url(''), 'https://agents.example.com:8443/base/');
    expect(HostAddress.parse('[::1]:18820')!.url(''), 'http://[::1]:18820/');
    expect(HostAddress.parse('::1')!.url(''), 'http://[::1]:18820/');
    expect(HostAddress.parse('http://203.0.113.8')!.display, 'http://203.0.113.8');
    for (final bad in ['', 'ftp://x', 'user@host', 'a.example.com:99999', 'a b']) {
      expect(HostAddress.parse(bad), isNull, reason: bad);
    }
    expect(HostAddress.parse('a.example.com')!.url('0'), isNull);
    // 表单拼出的地址和设备令牌的保存键一致。
    for (final raw in ['127.0.0.1', 'agents.example.com', 'agents.example.com:8443', '[::1]']) {
      final url = HostAddress.parse(raw)!.url('')!;
      expect(RemoteBackend.normalize(url).toString(), url);
    }
    const saved = SavedConnection(url: 'https://agents.example.com:8443/');
    expect(saved.address, 'agents.example.com:8443');
    expect(saved.title, 'agents.example.com');
    expect(const SavedConnection(url: 'http://127.0.0.1:18820/').title, '这台电脑');
    expect(SavedConnection.fromJson({'url': 'not a url'}), isNull);
  });

  test('历史连接：从旧版的最近主机迁移、记住名称并落盘', () async {
    final dir = await Directory.systemTemp.createTemp('agents_connections_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}${Platform.pathSeparator}prefs.json');
    file.writeAsStringSync(jsonEncode({
      'serverUrl': 'https://agents.example.com/',
      'recentHosts': ['https://agents.example.com/', 'http://127.0.0.1:18820/'],
    }));
    final first = AppSettings(store: PrefsStore(file: file, enabled: true));
    expect(first.connections.map((c) => c.url), ['https://agents.example.com/', 'http://127.0.0.1:18820/']);
    first.rememberConnection(url: 'http://127.0.0.1:18820/', name: '台式机', hostName: 'DESKTOP-1', hostVersion: '1.10.0');
    first.rememberConnection(url: 'https://agents.example.com/');
    expect(first.connections.first.url, 'https://agents.example.com/');
    expect(first.connectionFor('http://127.0.0.1:18820/')!.name, '台式机');
    first.renameConnection('https://agents.example.com/', '家里 · 经服务器');
    await first.flush();
    first.dispose();

    final second = AppSettings(store: PrefsStore(file: file, enabled: true));
    expect(second.connections.map((c) => c.title), ['家里 · 经服务器', '台式机']);
    expect(second.connections.last.hostName, 'DESKTOP-1');
    expect(second.connections.first.lastUsed, isNotNull);
    expect(second.serverUrl, 'https://agents.example.com/');
    second.forgetConnection('https://agents.example.com/');
    expect(second.serverUrl, 'http://127.0.0.1:18820/');
    expect(second.recentHosts, ['http://127.0.0.1:18820/']);
    second.dispose();
  });

  testWidgets('历史连接：已配对的一键登录，没配对的打开表单填配对码', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    DeviceTokens.debugMemory = {'https://agents.example.com/': 'token-1'};
    final app = _app([
      SavedConnection(url: 'https://agents.example.com/', name: '家里 · 经服务器', hostName: 'DESKTOP-1', lastUsed: DateTime.now()),
      const SavedConnection(url: 'http://127.0.0.1:18820/'),
    ]);
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    final calls = <_Call>[];
    await tester.pumpWidget(_wrap(app, calls));
    await _pump(tester, 400);
    expect(find.text('家里 · 经服务器'), findsOneWidget);
    expect(find.text('这台电脑'), findsOneWidget);
    expect(find.text('已配对'), findsOneWidget);
    expect(find.text('需配对码'), findsOneWidget);
    expect(find.byKey(const ValueKey('connect.address')), findsNothing);

    await tester.tap(find.text('这台电脑'));
    await _pump(tester, 400);
    expect(calls, isEmpty);
    expect(_text(tester, 'connect.address'), '127.0.0.1');
    expect(_text(tester, 'connect.port'), '18820');
    expect(find.textContaining('需要配对码'), findsWidgets);

    await tester.tap(find.text('家里 · 经服务器'));
    await _pump(tester, 5000);
    expect(calls, [('https://agents.example.com/', '', null)]);
    expect(find.text('工作区就绪'), findsOneWidget);
  });

  testWidgets('新连接：名称、粘贴的完整网址拆成地址和端口、配对码', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    DeviceTokens.debugMemory = {'http://127.0.0.1:18820/': 't'};
    final app = _app([const SavedConnection(url: 'http://127.0.0.1:18820/')]);
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    final calls = <_Call>[];
    await tester.pumpWidget(_wrap(app, calls));
    await _pump(tester, 400);
    await tester.tap(find.byKey(const ValueKey('connect.new')));
    await _pump(tester, 400);
    await tester.enterText(find.byKey(const ValueKey('connect.name')), '家里 · 经服务器');
    await tester.enterText(find.byKey(const ValueKey('connect.address')), 'https://Agents.Example.com:8443');
    await tester.enterText(find.byKey(const ValueKey('connect.code')), '123456');
    await _pump(tester, 200);
    expect(_text(tester, 'connect.address'), 'agents.example.com');
    expect(_text(tester, 'connect.port'), '8443');
    expect(find.text('将连接 https://agents.example.com:8443/'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('connect.submit')));
    await _pump(tester, 5000);
    expect(calls, [('https://agents.example.com:8443/', '123456', '家里 · 经服务器')]);
    expect(find.text('工作区就绪'), findsOneWidget);
  });

  testWidgets('令牌失效（401）：打开这条连接的表单，提示重新配对', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    DeviceTokens.debugMemory = {'https://agents.example.com/': 'stale'};
    final app = _app([const SavedConnection(url: 'https://agents.example.com/', name: '远程')]);
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    final calls = <_Call>[];
    await tester.pumpWidget(_wrap(app, calls, fail: const BackendException('设备需要配对', status: 401)));
    await _pump(tester, 400);
    await tester.tap(find.text('远程'));
    await _pump(tester, 1500);
    expect(calls.single.$2, '');
    expect(find.textContaining('配对已失效'), findsOneWidget);
    expect(_text(tester, 'connect.address'), 'agents.example.com');
    expect(_text(tester, 'connect.name'), '远程');
    expect(find.text('需配对码'), findsOneWidget);
  });

  testWidgets('删除历史连接会清掉保存的登录凭据', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    DeviceTokens.debugMemory = {'https://agents.example.com/': 'token-1', 'http://127.0.0.1:18820/': 'token-2'};
    final app = _app([
      const SavedConnection(url: 'https://agents.example.com/', name: '远程'),
      const SavedConnection(url: 'http://127.0.0.1:18820/'),
    ]);
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await tester.pumpWidget(_wrap(app, []));
    await _pump(tester, 400);
    await tester.tap(find.descendant(
      of: find.byKey(const ValueKey('connect.saved.https://agents.example.com/')),
      matching: find.byIcon(Icons.more_vert_rounded),
    ));
    await _pump(tester, 400);
    await tester.tap(find.text('删除'));
    await _pump(tester, 400);
    expect(find.text('删除这条连接？'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await _pump(tester, 400);
    expect(app.settings.connections.map((c) => c.url), ['http://127.0.0.1:18820/']);
    expect(DeviceTokens.debugMemory!.keys, ['http://127.0.0.1:18820/']);
    expect(find.text('远程'), findsNothing);
  });

  for (final phone in [false, true]) {
    testWidgets('历史连接和表单在${phone ? '手机' : '窄窗口'}上不溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      if (phone) debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      DeviceTokens.debugMemory = {'https://agents.example.com/': 't'};
      final app = _app([
        SavedConnection(
          url: 'https://a-very-long-subdomain.agents.example.com:8443/',
          name: '一个很长很长的名字 · 家里台式机经过香港服务器转发',
          hostName: 'DESKTOP-WITH-A-LONG-NAME',
          lastUsed: DateTime.now().subtract(const Duration(days: 3)),
        ),
        const SavedConnection(url: 'https://agents.example.com/'),
      ]);
      addTearDown(() async {
        await app.disconnect();
        app.dispose();
      });
      await tester.pumpWidget(_wrap(app, []));
      await _pump(tester, 400);
      await tester.tap(find.byKey(const ValueKey('connect.new')));
      await _pump(tester, 400);
      expect(find.byKey(const ValueKey('connect.port')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
