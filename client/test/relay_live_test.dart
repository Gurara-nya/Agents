
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/device_tokens.dart';
import 'package:agents_client/data/relay.dart';
import 'package:agents_client/data/remote_backend.dart';
import 'package:flutter_test/flutter_test.dart';

/// 真机联调（不进 CI）：本机起一个转发服务和一台主机后运行，例如
///   flutter test test/relay_live_test.dart --dart-define=RELAY_SERVER=127.0.0.1 --dart-define=RELAY_PORT=28900 \
///     --dart-define=RELAY_KEY=... --dart-define=RELAY_FP=... --dart-define=RELAY_HOST_ID=... --dart-define=PAIR_CODE=123456
const _server = String.fromEnvironment('RELAY_SERVER');
const _port = int.fromEnvironment('RELAY_PORT');
const _key = String.fromEnvironment('RELAY_KEY');
const _fp = String.fromEnvironment('RELAY_FP');
const _hostId = String.fromEnvironment('RELAY_HOST_ID');
const _code = String.fromEnvironment('PAIR_CODE');

void main() {
  setUp(() => DeviceTokens.debugMemory = {});
  tearDown(() => DeviceTokens.debugMemory = null);

  test('真实转发服务：证书核对、主机列表、配对、同步和事件流', () async {
    // 第一次连接：拿到服务器出示的指纹，和服务器上 info 显示的一致。
    final first = await fetchRelayHosts(server: _server, port: _port, key: _key, fingerprint: '')
        .then<Object>((v) => v, onError: (Object e) => e);
    expect(first, isA<UntrustedRelayCertificate>());
    expect((first as UntrustedRelayCertificate).fingerprint, _fp);

    // 指纹不对时同样拒绝。
    final wrongPin = await fetchRelayHosts(server: _server, port: _port, key: _key, fingerprint: 'AB' * 32)
        .then<Object>((v) => v, onError: (Object e) => e);
    expect(wrongPin, isA<UntrustedRelayCertificate>());
    expect((wrongPin as UntrustedRelayCertificate).changed, isTrue);

    final wrongKey = await fetchRelayHosts(server: _server, port: _port, key: 'wrong', fingerprint: _fp)
        .then<Object>((v) => v, onError: (Object e) => e);
    expect(wrongKey, isA<BackendException>());
    expect((wrongKey as BackendException).code, 'relay_key');

    final hosts = await fetchRelayHosts(server: _server, port: _port, key: _key, fingerprint: _fp);
    final host = hosts.firstWhere((h) => h.id == _hostId);
    expect(host.online, isTrue);

    final url = relayHostUrl(_server, _port, _hostId);
    final backend = RemoteBackend(
      baseUrl: url,
      pairingCode: _code,
      deviceName: 'relay live test',
      label: host.name,
      relayKey: _key,
      relayPin: _fp,
    );
    final info = await backend.connect(onStep: (_) {});
    expect(info.version, isNotEmpty);
    expect(DeviceTokens.debugMemory![url], isNotEmpty, reason: '配对后按经转发的地址保存设备令牌');
    expect(await backend.listProjects(), isA<List>());
    expect(await backend.ping(), greaterThanOrEqualTo(0));

    // WebSocket 事件流经同一个只认指纹的 HttpClient。
    final events = <Object>[];
    final sub = backend.events.listen(events.add);
    backend.startEvents();
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await backend.ping(), greaterThanOrEqualTo(0));
    await sub.cancel();
    await backend.close();

    // 换一个只带设备令牌的新连接：一键登录也能过。
    final again = RemoteBackend(baseUrl: url, deviceName: 'relay live test', relayKey: _key, relayPin: _fp);
    final second = await again.connect(onStep: (_) {});
    expect(second.name, info.name);
    await again.close();
  }, skip: _server.isEmpty, timeout: const Timeout(Duration(minutes: 2)));
}
