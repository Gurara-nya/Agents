import 'dart:async';
import 'dart:convert';

import 'package:agents_client/core/file_links.dart';
import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/backend.dart';
import 'package:agents_client/data/mock_backend.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/connect/connect_screen.dart';
import 'package:agents_client/ui/sheets/file_preview_sheet.dart';
import 'package:agents_client/ui/widgets/markdown_text.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Host extends MockBackend {
  bool failConnect = false;
  Completer<void>? network;
  final reads = <(String, String, int?, int)>[];
  bool failNextPage = true;
  final renders = <int>[];

  @override
  bool get isDemo => false;
  @override
  Future<HostCapabilities> capabilities() async => const HostCapabilities(localClient: false);
  @override
  Future<HostInfo> connect({void Function(ConnectStep step)? onStep}) async {
    for (final step in ConnectStep.values) {
      onStep?.call(step);
    }
    if (failConnect) throw const BackendException('配对失败');
    await network?.future;
    return const HostInfo(name: 'host', version: '1.3.0');
  }

  @override
  Future<FilePreviewData> previewProjectFile(
    String projectId,
    String path, {
    int page = 0,
    int offset = 0,
    int limit = 40,
    int? line,
  }) async {
    reads.add((projectId, path, line, offset));
    if (path.endsWith('.pdf')) {
      return FilePreviewData(name: 'review.pdf', kind: 'pdf', page: page, pages: 10, etag: 'pdf-v1');
    }
    if (offset > 0 && failNextPage) {
      failNextPage = false;
      throw const BackendException('连接中断');
    }
    return FilePreviewData(
      name: '文档.py',
      kind: 'code',
      text: offset == 0 ? 'print(42)\n' : 'done',
      etag: 'v1',
      startLine: line ?? 1,
      nextOffset: offset == 0 ? 80 : null,
    );
  }

  @override
  Future<Uint8List> renderProjectFile(String projectId, String path, {int page = 0, int edge = 1024}) async {
    renders.add(page);
    return base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1sAAAAASUVORK5CYII=');
  }
}

Future<void> _pump(WidgetTester t, int ms) async {
  for (var elapsed = 0; elapsed < ms; elapsed += 20) {
    await t.pump(const Duration(milliseconds: 20));
  }
}

Widget _wrap(AppController app, Widget child) => AppScope(
  controller: app,
  child: MaterialApp(
    theme: buildTheme(AppColors.dark),
    home: Scaffold(body: child),
  ),
);

void main() {
  test('主机引用保留文件名里的井号，支持编码、盘符、UNC 和远程代理前缀', () {
    expect(cleanRawFileDestination('file:///C:/My%20Docs/a%23b.py#L12-L14'), 'C:/My Docs/a#b.py');
    expect(fileReferenceLine('file:///C:/My%20Docs/a%23b.py#L12-L14'), 12);
    expect(cleanRawFileDestination('/C:/项目/a.py:7:2'), 'C:/项目/a.py');
    expect(cleanRawFileDestination('file://share/projects/a.md'), '//share/projects/a.md');
    final base = Uri.parse('https://work.example/team/');
    final attachment = hostFileLink('https://work.example/team/api/v1/rooms/r/attachments/a/content', base: base);
    expect(attachment?.attachmentId, 'a');
    expect(hostFileLink('https://elsewhere.example/team/api/v1/rooms/r/attachments/a/content', base: base), isNull);
    expect(hostFileLink('https://work.example/other/api/v1/rooms/r/attachments/a/content', base: base), isNull);
    expect(hostFileLink('/api/v1/projects/p/files/preview?path=src%2Fa.py')?.relativePath, 'src/a.py');
    expect(hostFileLink('/api/v1/projects/p/files/preview?path=..%2Foutside'), isNull);
    expect(relativizeUnderRoot('/Other/X.py', '/other'), isNull);
  });

  testWidgets('手机通过主机点击引用到具体行，续页失败保留正文并可重试', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    tester.view.physicalSize = const Size(320, 680);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });
    final app = AppController(AppSettings());
    final host = _Host();
    await app.connect(host);
    app.registerProject(const Project(id: 'paper', name: '论文', path: r'G:\My Paper', rooms: []));
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await tester.pumpWidget(
      _wrap(
        app,
        const MarkdownText(
          '见 **[报告](<file:///G:/My%20Paper/文档.py:42>)**、src/other.dart:9、【F:lib/main.dart†L4-L7】和 '
          '\u0060data/table.csv\u0060。版本 1.3.0 和 https://outside.example/remote.pdf。\n\n'
          '\u0060\u0060\u0060text\nsrc/in_block.py\n\u0060\u0060\u0060',
          projectId: 'paper',
        ),
      ),
    );
    await _pump(tester, 400);
    expect(find.byType(MarkdownFileChip), findsNWidgets(4));
    await tester.tap(find.text('报告:42'));
    await _pump(tester, 600);
    expect(host.reads.single, ('paper', '文档.py', 42, 0));
    expect(find.text('引用第 42 行'), findsOneWidget);
    expect(find.byTooltip('文件操作'), findsOneWidget);
    expect(find.text('打开所在位置'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('继续加载更多内容'));
    await _pump(tester, 200);
    expect(find.textContaining('print(42)', findRichText: true), findsWidgets);
    await tester.tap(find.text('加载失败，重试这一页'));
    await _pump(tester, 200);
    expect(host.reads.last, ('paper', '文档.py', null, 80));
    expect(find.textContaining('done', findRichText: true), findsWidgets);
    await tester.tap(find.byTooltip('关闭'));
    await _pump(tester, 700);
    expect(find.byType(FilePreviewSheet), findsNothing);
  });

  testWidgets('PDF 引用打开指定页，返回已看页面复用图像，长文档可跳页', (tester) async {
    tester.view.physicalSize = const Size(390, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = AppController(AppSettings());
    final host = _Host();
    await app.connect(host);
    addTearDown(() async {
      await app.disconnect();
      app.dispose();
    });
    await tester.pumpWidget(_wrap(app, const MarkdownText('[审阅稿](review.pdf#page=3)', projectId: 'p')));
    await _pump(tester, 400);
    await tester.tap(find.text('审阅稿'));
    await _pump(tester, 700);
    expect(find.text('第 3 / 10 页'), findsOneWidget);
    await tester.tap(find.text('下一页'));
    await _pump(tester, 250);
    await tester.tap(find.text('上一页'));
    await _pump(tester, 250);
    expect(host.renders, [2, 3]);
    await tester.tap(find.text('第 3 / 10 页'));
    await _pump(tester, 400);
    await tester.enterText(find.byType(TextField), '9');
    await tester.pump();
    await tester.tap(find.text('跳转'));
    await _pump(tester, 500);
    expect(host.renders.last, 8);
    expect(find.text('第 9 / 10 页'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final outcome in ['fast', 'slow', 'fail', 'cancel']) {
    testWidgets('连接动画 $outcome', (tester) async {
      final app = AppController(AppSettings())..trySavedDeviceAtStartup = false;
      final host = _Host()..failConnect = outcome == 'fail';
      if (outcome == 'slow' || outcome == 'cancel') host.network = Completer<void>();
      addTearDown(() async {
        await app.disconnect();
        app.dispose();
      });
      await tester.pumpWidget(
        _wrap(
          app,
          ListenableBuilder(
            listenable: app,
            builder: (_, _) => app.connected ? const Text('工作区就绪') : ConnectScreen(createDemoBackend: () => host),
          ),
        ),
      );
      await _pump(tester, 400);
      await tester.ensureVisible(find.text('进入演示模式'));
      await tester.tap(find.text('进入演示模式'));
      await _pump(tester, 100);
      expect(find.text('工作区就绪'), findsNothing);
      if (outcome == 'fail') {
        expect(find.text('配对失败'), findsOneWidget);
        return;
      }
      if (outcome == 'cancel') {
        await tester.ensureVisible(find.text('取消连接'));
        await tester.tap(find.text('取消连接'));
        host.network!.complete();
        await _pump(tester, 4200);
        expect(app.phase, ConnectionPhase.disconnected);
        expect(find.text('工作区就绪'), findsNothing);
        return;
      }
      await _pump(tester, 3600);
      expect(find.text('工作区就绪'), findsNothing);
      if (outcome == 'slow') {
        await _pump(tester, 650);
        expect(app.connected, isFalse);
        host.network!.complete();
      }
      await _pump(tester, outcome == 'slow' ? 1800 : 550);
      expect(find.text('工作区就绪'), findsOneWidget);
      await _pump(tester, 350);
    });
  }
}
