import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agents_client/app.dart';
import 'package:agents_client/data/device_tokens.dart';
import 'package:agents_client/data/remote_backend.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// 真实数据下的流畅度：逐个打开圆桌、匀速滚动聊天记录，记录每帧构建与光栅化耗时。
///
/// 需要一台可配对的主机（测试自己向主机的设置页要配对码）：
/// ```
/// flutter drive --profile -d windows --driver=test_driver/perf_driver.dart --target=integration_test/perf_test.dart
///   --dart-define=AGENTS_QA_URL=http://127.0.0.1:28844
///   --dart-define=AGENTS_QA_SETTINGS=<主机数据目录>\settings-page.json
/// ```
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  const url = String.fromEnvironment('AGENTS_QA_URL');
  const settingsFile = String.fromEnvironment('AGENTS_QA_SETTINGS');

  Future<String> pairingCode() async {
    final info = jsonDecode(await File(settingsFile).readAsString()) as Map<String, Object?>;
    final client = HttpClient();
    try {
      final req = await client.postUrl(Uri.parse('http://127.0.0.1:${info['port']}/host-settings/api/pair'));
      req.headers.set('X-Agents-Settings-Key', info['key']! as String);
      req.headers.contentType = ContentType.json;
      req.write('{}');
      final res = await req.close();
      final body = jsonDecode(await res.transform(utf8.decoder).join()) as Map<String, Object?>;
      return body['code']! as String;
    } finally {
      client.close();
    }
  }

  testWidgets('打开圆桌与滚动聊天记录的帧耗时', (tester) async {
    DeviceTokens.debugMemory = {};

    Future<void> frames(int ms) async {
      final end = DateTime.now().add(Duration(milliseconds: ms));
      while (DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }

    Future<void> until(bool Function() ready, {int seconds = 60}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (!ready() && DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(ready(), isTrue);
    }

    /// 每帧滚动 [step] 像素（约每秒 2400 像素，接近手指快速拖动），直到到头。
    Future<int> sweep(ScrollableState s, {required bool older, double step = 40, int maxFrames = 900}) async {
      var n = 0;
      for (; n < maxFrames; n++) {
        final p = s.position;
        final next = (older ? p.pixels + step : p.pixels - step).clamp(p.minScrollExtent, p.maxScrollExtent);
        if (next == p.pixels) {
          if (!older) break;
          // 到顶时可能还在加载更早的消息：等一会儿看看还能不能继续往上。
          await frames(600);
          if (s.position.pixels >= s.position.maxScrollExtent) break;
          continue;
        }
        p.jumpTo(next);
        await tester.pump(const Duration(milliseconds: 16));
      }
      return n;
    }

    await tester.pumpWidget(const AgentsApp(host: url));
    await until(() => find.byKey(const ValueKey('connect.code')).evaluate().isNotEmpty);
    final code = await pairingCode();
    final starting = AppScope.read(tester.element(find.byKey(const ValueKey('connect.code'))));
    unawaited(starting.connect(RemoteBackend(baseUrl: url, pairingCode: code, deviceName: 'perf')));
    await until(() => find.byType(WorkspaceShell).evaluate().isNotEmpty);
    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
    await frames(1500);

    final rooms = [for (final p in app.projects) ...app.roomsOf(p)];
    final notes = <String, Object?>{};
    await binding.watchPerformance(() => frames(3000), reportKey: 'idle');
    for (final room in rooms) {
      final watch = Stopwatch()..start();
      await binding.watchPerformance(() async {
        unawaited(app.selectRoom(room.id));
        await until(() {
          final c = app.roomController;
          return c != null && c.roomId == room.id && c.hasSnapshot && !c.loading;
        });
        notes['open ${room.name} ms'] = watch.elapsedMilliseconds;
        await frames(1500);
      }, reportKey: 'open ${room.name}');
      final list = find.byWidgetPredicate((w) => w is ListView && w.reverse);
      if (list.evaluate().isEmpty) continue;
      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: list.first, matching: find.byType(Scrollable)).first,
      );
      await binding.watchPerformance(() async {
        final up = await sweep(scrollable, older: true);
        final down = await sweep(scrollable, older: false);
        notes['scroll ${room.name} frames'] = '$up up / $down down';
      }, reportKey: 'scroll ${room.name}');
    }
    // 第二遍：重新打开（超出内存里保留的圆桌数后，从本机缓存先显示）。
    for (final room in rooms) {
      final watch = Stopwatch()..start();
      await binding.watchPerformance(() async {
        unawaited(app.selectRoom(room.id));
        var shown = false;
        await until(() {
          final c = app.roomController;
          if (!shown && c != null && c.roomId == room.id && c.hasSnapshot) {
            shown = true;
            notes['reopen ${room.name} shown ms'] = watch.elapsedMilliseconds;
          }
          return c != null && c.roomId == room.id && c.hasSnapshot && !c.loading;
        });
        notes['reopen ${room.name} ms'] = watch.elapsedMilliseconds;
        await frames(1500);
      }, reportKey: 'reopen ${room.name}');
    }
    binding.reportData = {...?binding.reportData, 'notes': notes};
  });
}
