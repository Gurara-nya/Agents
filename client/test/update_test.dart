import 'dart:convert';
import 'dart:io';

import 'package:agents_client/core/sha256.dart';
import 'package:agents_client/core/version.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/updates.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/state/update_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// server/tests/fixtures/relay_test.crt 的 SHA-256 指纹。
const _pin = 'FF:06:7D:C5:20:E0:60:0A:F9:A2:E8:17:F2:32:A6:7E:81:DA:DE:AF:EE:9B:AD:74:9F:5F:49:C0:6B:92:82:CF';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Windows 客户端优先选择独立 MSI，旧清单和主机包不会混淆', () {
    final controller = UpdateController(settings: AppSettings(), backend: () => null, platform: 'windows');
    addTearDown(controller.dispose);
    controller.latest = UpdateInfo.fromJson({
      'version': kClientVersion,
      'files': [
        {'platform': 'windows', 'name': 'agents-$kClientVersion-windows-x64.zip', 'kind': 'zip'},
        {'platform': 'windows', 'name': 'agents-client-$kClientVersion-windows-x64.msi', 'kind': 'host-msi'},
        {'platform': 'windows', 'name': 'agents-host-$kClientVersion-windows-x64.msi', 'kind': 'host-msi'},
      ],
    });
    expect(controller.package?.name, 'agents-client-$kClientVersion-windows-x64.msi');
    expect(controller.package?.kind, 'client-msi');
    expect(controller.hostPackage?.name, 'agents-host-$kClientVersion-windows-x64.msi');
    expect(controller.hasNewer, isFalse);
    expect(controller.canInstallCurrent, isTrue);
  });
  test('Ubuntu 将旧清单中同为 deb 的主机包和客户端分开', () {
    final controller = UpdateController(settings: AppSettings(), backend: () => null, platform: 'linux');
    addTearDown(controller.dispose);
    controller.latest = UpdateInfo.fromJson({
      'version': '1.99.0',
      'files': [
        {'platform': 'linux', 'name': 'agents-host_1.99.0_amd64.deb', 'kind': 'deb'},
        {'platform': 'linux', 'name': 'agents-client_1.99.0_amd64.deb', 'kind': 'deb'},
      ],
    });
    expect(controller.package?.name, 'agents-client_1.99.0_amd64.deb');
    expect(controller.hostPackage?.name, 'agents-host_1.99.0_amd64.deb');
    controller.downloading = controller.package;
    controller.downloaded = File("user's downloads/程序.deb");
    expect(controller.aptCommand, startsWith("sudo apt install '"));
    expect(controller.aptCommand, contains("user'\"'\"'s downloads"));
    expect(controller.aptCommand, endsWith("程序.deb'"));
  });
  // These tests use a real loopback TLS fixture.
  HttpOverrides.global = null;
  test('版本号比较', () {
    expect(compareVersions('1.12.0', '1.11.9'), greaterThan(0));
    expect(compareVersions('1.12.0', '1.12.0+21'), 0);
    expect(compareVersions('1.9.0', '1.10.0'), lessThan(0));
    expect(compareVersions('2.0', '1.99.99'), greaterThan(0));
    expect(compareVersions('1.12.1-beta', '1.12.0'), greaterThan(0));
  });

  test('分块计算 SHA-256 和一次算完一致', () {
    final data = List<int>.generate(100003, (i) => (i * 31) % 256);
    final whole = hexOf(sha256(data));
    for (final step in [1, 7, 63, 64, 65, 4096, 100003]) {
      final h = Sha256();
      for (var i = 0; i < data.length; i += step) {
        h.add(data.sublist(i, (i + step).clamp(0, data.length)));
      }
      expect(hexOf(h.close()), whole, reason: 'step $step');
    }
    expect(hexOf(sha256(utf8.encode('abc'))), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
  });

  group('更新服务器', () {
    late HttpServer server;
    late Directory dir;
    late List<int> apk;
    late Map<String, Object?> manifest;
    final ranges = <String?>[];

    setUp(() async {
      final ctx = SecurityContext()
        ..useCertificateChain('../server/tests/fixtures/relay_test.crt')
        ..usePrivateKey('../server/tests/fixtures/relay_test.key');
      server = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, ctx);
      apk = List<int>.generate(300000, (i) => i % 251);
      manifest = {
        'version': '1.99.0',
        'notes': ['离线查看', '统一的提示'],
        'published': '2026-12-10T08:00:00Z',
        'files': [
          {
            'name': 'agents-1.99.0-android.apk',
            'platform': 'android',
            'kind': 'apk',
            'size': apk.length,
            'sha256': hexOf(sha256(apk)),
            'url': 'files/agents-1.99.0-android.apk',
          },
          {'name': 'agents-host-1.99.0-windows-x64.msi', 'platform': 'windows', 'kind': 'host-msi', 'size': 3, 'sha256': '00', 'url': 'files/x.msi'},
        ],
      };
      ranges.clear();
      server.listen((req) async {
        final res = req.response;
        if (req.uri.path == '/updates/v1/latest.json') {
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode(manifest));
        } else if (req.uri.path == '/updates/v1/files/agents-1.99.0-android.apk') {
          final range = req.headers.value('range');
          ranges.add(range);
          final start = range == null ? 0 : int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
          if (start > 0) {
            res.statusCode = 206;
            res.headers.set('Content-Range', 'bytes $start-${apk.length - 1}/${apk.length}');
          }
          res.contentLength = apk.length - start;
          res.add(apk.sublist(start));
        } else {
          res.statusCode = 404;
        }
        await res.close();
      });
      dir = Directory.systemTemp.createTempSync('agents-update-test-');
    });

    tearDown(() async {
      await server.close(force: true);
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    UpdateSource source({String pin = _pin}) => UpdateSource(server: '127.0.0.1', port: server.port, fingerprint: pin);

    test('Android 下载与安装共用原生私有目录，安装时带清单摘要', () async {
      const channel = MethodChannel('agents/window');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      MethodCall? install;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getUpdateDirectory') return dir.path;
        install = call;
        return 'settings';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final settings = AppSettings()
        ..updateServer = '127.0.0.1:${server.port}'
        ..updateFingerprint = _pin;
      final updates = UpdateController(settings: settings, backend: () => null, platform: 'android');
      addTearDown(updates.dispose);
      await updates.check();
      await updates.download();
      expect(updates.stage, UpdateStage.downloaded);
      expect(updates.downloaded?.parent.path, dir.path);
      expect(await updates.install(), contains('自动'));
      expect(install?.method, 'installApk');
      expect(install?.arguments, {'path': updates.downloaded!.path, 'sha256': hexOf(sha256(apk))});
      messenger.setMockMethodCallHandler(channel, (_) async {
        throw PlatformException(code: 'no_installer', message: '系统安装程序不可用');
      });
      expect(await updates.install(), '系统安装程序不可用');
    });

    test('下载前拒绝含路径的文件名', () async {
      final file = UpdateFile(
        name: '../outside.apk', platform: 'android', kind: 'apk',
        size: apk.length, sha256: hexOf(sha256(apk)), url: 'files/agents-1.99.0-android.apk',
      );
      await expectLater(downloadUpdate(source(), file, Directory('${dir.path}/updates')),
          throwsA(isA<BackendException>().having((e) => e.message, 'message', contains('文件名'))));
      expect(ranges, isEmpty);
      expect(dir.listSync(), isEmpty);
    });

    test('旧目录中通过清单校验的 APK 可以直接用于更新', () async {
      final info = await fetchLatestUpdate(source());
      final file = info.file('android', 'apk')!;
      final legacy = Directory('${dir.path}/code_cache/updates')..createSync(recursive: true);
      final current = Directory('${dir.path}/cache/updates');
      File('${legacy.path}/${file.name}').writeAsBytesSync(apk);
      final got = await downloadUpdate(source(), file, current, legacyDirectory: legacy);
      expect(got.parent.path, current.path);
      expect(got.readAsBytesSync(), apk);
      expect(ranges, isEmpty);
    });

    test('读清单，断点续传下载并核对 SHA-256；校验不对时删掉重来', () async {
      final info = await fetchLatestUpdate(source());
      expect(info.version, '1.99.0');
      expect(info.notes, ['离线查看', '统一的提示']);
      final file = info.file('android', 'apk')!;
      // 上次下到一半。
      File('${dir.path}${Platform.pathSeparator}${file.name}.part').writeAsBytesSync(apk.sublist(0, 100000));
      final seen = <int>[];
      final got = await downloadUpdate(source(), file, dir, onProgress: (r, _) => seen.add(r));
      expect(ranges.single, 'bytes=100000-');
      expect(got.readAsBytesSync(), apk);
      expect(seen.last, apk.length);
      // 再下一次：已经下载并核对过，直接返回。
      await downloadUpdate(source(), file, dir);
      expect(ranges.length, 1);

      final broken = UpdateFile(name: 'agents-1.99.0-android.apk', platform: 'android', kind: 'apk', size: apk.length, sha256: '00' * 32, url: file.url);
      got.deleteSync();
      await expectLater(downloadUpdate(source(), broken, dir), throwsA(isA<BackendException>()));
      expect(dir.listSync(), isEmpty);
    });

    test('证书和记住的不一致时拒绝连接', () async {
      await expectLater(
        fetchLatestUpdate(source(pin: 'AA:${'00:' * 30}BB')),
        throwsA(isA<BackendException>().having((e) => e.message, 'message', contains('证书'))),
      );
    });

    test('检查 → 下载：手动指定的更新服务器、找本平台的安装包', () async {
      final settings = AppSettings()
        ..updateServer = '127.0.0.1:${server.port}'
        ..updateFingerprint = _pin;
      final updates = UpdateController(settings: settings, backend: () => null, platform: 'android');
      expect(updates.source?.label, '127.0.0.1:${server.port}');
      await updates.check();
      expect(updates.stage, UpdateStage.available);
      expect(updates.hasNewer, isTrue);
      expect(updates.package?.name, 'agents-1.99.0-android.apk');
      expect(updates.hostPackage, isNull);
      final win = UpdateController(settings: settings, backend: () => null, platform: 'windows')..latest = updates.latest;
      expect(win.hostPackage?.kind, 'host-msi');
      updates.dispose();
      win.dispose();

      final none = UpdateController(settings: AppSettings(), backend: () => null, platform: 'android');
      await none.check();
      expect(none.stage, UpdateStage.failed);
      expect(none.error, contains('还不知道去哪里检查更新'));
      none.dispose();
    });
  });
}
