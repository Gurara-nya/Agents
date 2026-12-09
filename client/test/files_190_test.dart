import 'package:agents_client/app.dart';
import 'package:agents_client/core/fuzzy.dart';
import 'package:agents_client/core/syntax.dart';
import 'package:agents_client/core/theme.dart';
import 'package:agents_client/data/mock_files.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/state/prefs_store.dart';
import 'package:agents_client/state/settings.dart';
import 'package:agents_client/ui/chat/path_completion.dart';
import 'package:agents_client/ui/sheets/file_finder_sheet.dart';
import 'package:agents_client/ui/sheets/file_preview_sheet.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:agents_client/ui/widgets/code_viewer.dart';
import 'package:agents_client/ui/widgets/fit_text.dart';
import 'package:agents_client/ui/widgets/markdown_text.dart';
import 'package:agents_client/ui/widgets/toast.dart';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

/// 1.9：输入框路径补全、快速打开、统一提示与不截断的文字。
void main() {
  group('路径片段识别', () {
    PathToken? at(String text, [int? cursor]) => pathTokenAt(text, cursor ?? text.length);

    test('目录逐级补全', () {
      final t = at('看一下 src/sync/re')!;
      expect((t.dir, t.partial, t.fuzzy, t.start), ('src/sync', 're', false, 4));
      final root = at('./doc')!;
      expect((root.dir, root.partial, root.prefix), ('', 'doc', './'));
      final win = at(r'lib\ui\ch')!;
      expect((win.dir, win.partial, win.separator), ('lib/ui', 'ch', r'\'));
      expect(at('src/')!.partial, '');
    });

    test('中文紧贴路径时从英文开始', () {
      final t = at('请修改src/sync/ret')!;
      expect((t.dir, t.partial), ('src/sync', 'ret'));
      expect(t.start, 3);
    });

    test('@ 名字做全项目搜索，可以关掉', () {
      final t = at('看 @ledger')!;
      expect((t.fuzzy, t.partial, t.start), (true, 'ledger', 2));
      expect(pathTokenAt('看 @ledger', 9, allowFuzzy: false), isNull);
      expect(at('@src/sy')!.dir, 'src');
    });

    test('不是路径的不触发', () {
      expect(at('hello world'), isNull);
      expect(at('https://example.com/a'), isNull);
      expect(at(r'C:\Users\me'), isNull);
      expect(at('/etc/hosts'), isNull);
      expect(at('../secret/x'), isNull);
      expect(at('src/sync and more', 6), isNull, reason: '光标在单词中间');
    });

    test('补全后的文本', () {
      const dir = DirEntry(path: 'src/sync', name: 'sync');
      const file = DirEntry(path: 'src/sync/retry.py', name: 'retry.py', isDirectory: false);
      final t1 = at('看 src/sy')!;
      expect(applyPathCompletion('看 src/sy', t1, dir), (text: '看 src/sync/', cursor: 11));
      final t2 = at('看 src/sync/re')!;
      expect(applyPathCompletion('看 src/sync/re', t2, file).text, '看 src/sync/retry.py ');
      final t3 = at('看 @retry 吧', 8)!;
      expect(applyPathCompletion('看 @retry 吧', t3, file).text, '看 src/sync/retry.py 吧');
      final t4 = at(r'lib\s')!;
      expect(applyPathCompletion(r'lib\s', t4, dir).text, r'lib\sync\');
      final t5 = at('./s')!;
      expect(applyPathCompletion('./s', t5, dir).text, './sync/');
    });
  });

  group('模糊匹配与演示文件', () {
    test('排序与主机一致', () {
      int? s(String path, String q) => fuzzyQueryScore(path, path.split('/').last, q);
      expect(s('src/sync/retry.py', 'retry.py')! > s('tests/test_retry.py', 'retry.py')!, isTrue);
      expect(s('src/sync/retry.py', 'retry')! > s('docs/retry-policy.md', 'retry')!, isTrue);
      expect(s('src/sync/retry.py', 'zzz'), isNull);
      expect(s('src/sync/retry.py', 'src/sync'), isNotNull);
      expect(s('src/sync/retry.py', 'sync rty'), isNotNull);
      expect(fuzzyHighlights('retry.py', 'rty'), {0, 2, 4});
    });

    test('演示项目的搜索、最近与目录', () {
      final dirs = {'src', 'src/sync', 'tests', 'docs'};
      final hit = demoSearch('p-sync', dirs, 'ledger');
      expect(hit.items.first.path, 'src/sync/ledger.py');
      final recent = demoSearch('p-sync', dirs, '');
      expect(recent.recent, isTrue);
      expect(recent.items.first.path, 'tests/test_retry.py');
      final listing = demoDirectoryEntries('p-sync', 'src/sync', dirs);
      expect(listing.first.isDirectory, isFalse, reason: 'src/sync 下没有登记的子目录');
      expect(listing.map((e) => e.name), contains('retry.py'));
      expect(demoDirectoryEntries('p-sync', '', dirs).first.name, 'docs');
    });
  });

  group('不截断与统一提示', () {
    testWidgets('PathText 保留文件名', (tester) async {
      const style = TextStyle(fontSize: 12);
      const path = 'client/lib/ui/sheets/file_preview_sheet.dart';
      final shown = PathText.fit(path, style, 420);
      expect(shown, endsWith('/file_preview_sheet.dart'));
      expect(shown, contains('…'));
      expect(PathText.fit(path, style, 2000), path);
      expect(PathText.fit('a_really_long_file_name_without_dirs.dart', style, 80), startsWith('…'));
    });

    testWidgets('FitText 被截断时才有提示', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: Column(children: [
            SizedBox(width: 60, child: FitText('一段很长很长很长的说明文字')),
            SizedBox(width: 400, child: FitText('短')),
          ]),
        ),
      ));
      await tester.pump();
      final tips = tester.widgetList<Tooltip>(find.byType(Tooltip)).map((t) => t.message).toList();
      expect(tips, ['一段很长很长很长的说明文字', ''], reason: '只有被截断的那一段有全文提示');
    });

    test('记住看过新功能的版本；偏好文件已存在才算升级', () async {
      final dir = Directory.systemTemp.createTempSync('agents-prefs-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/prefs.json');
      final fresh = AppSettings(store: PrefsStore(file: file));
      expect((fresh.persistent, fresh.hadPrefs, fresh.lastSeenVersion), (true, false, null));
      fresh.update((s) => s.lastSeenVersion = '1.9.0');
      await fresh.flush();
      final again = AppSettings(store: PrefsStore(file: file));
      expect((again.hadPrefs, again.lastSeenVersion), (true, '1.9.0'));
      fresh.dispose();
      again.dispose();
    });

    test('提示条按文案着色', () {
      expect(Toasts.guess('下载失败：超时'), ToastKind.error);
      expect(Toasts.guess('单条消息最多附加 16 个文件'), ToastKind.warning);
      expect(Toasts.guess('已复制文件路径'), ToastKind.success);
      expect(Toasts.guess('演示模式模拟打开位置'), ToastKind.info);
    });
  });

  group('文件识别与语法高亮', () {
    Widget host(Widget child) => MaterialApp(theme: buildTheme(AppColors.dark), home: Scaffold(body: child));

    testWidgets('中文紧贴的路径识别为文件，框架名不算', (tester) async {
      await tester.pumpWidget(host(const MarkdownText('请修改src/sync/retry.py:42的逻辑，参考 Node.js 文档和 docs/design.md。')));
      final chips = tester.widgetList<MarkdownFileChip>(find.byType(MarkdownFileChip)).map((c) => c.destination).toList();
      expect(chips, ['src/sync/retry.py:42', 'docs/design.md']);
    });

    test('Python：关键字、字符串、注释、装饰器、跨行字符串', () {
      final h = LineHighlighter(syntaxFor('a.py')!);
      Set<Tok> kinds(String line) => h.line(line).map((t) => t.kind).toSet();
      expect(kinds('@pytest.fixture'), contains(Tok.decorator));
      expect(kinds('def run(x): return "ok"  # done'), containsAll([Tok.keyword, Tok.function, Tok.string, Tok.comment]));
      expect(kinds('doc = """first'), contains(Tok.string));
      expect(h.line('still inside').single.kind, Tok.string);
      expect(kinds('end""" + 1'), containsAll([Tok.string, Tok.number]));
    });

    test('JSON 键、Diff 行、按文件名选语言', () {
      final json = LineHighlighter(syntaxFor('package.json')!);
      expect(json.line('  "name": "agents",').map((t) => t.kind).toList(), [Tok.property, Tok.string]);
      final diff = LineHighlighter(syntaxFor('x.patch')!);
      expect(diff.line('+added').single.kind, Tok.inserted);
      expect(diff.line('-gone').single.kind, Tok.deleted);
      expect(syntaxFor('Dockerfile')?.id, 'shell');
      expect(syntaxFor('notes.txt'), isNull);
      expect(syntaxFor('tsx')?.id, 'js');
    });

    testWidgets('代码查看器：查找、换行切换、引用行', (tester) async {
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final text = List.generate(120, (i) => i == 77 ? 'needle = 1  # needle' : 'line_$i = $i').join('\n');
      await tester.pumpWidget(host(CodeViewer(text: text, fileName: 'demo.py', citedLine: 50)));
      await tester.pumpAndSettle();
      expect(find.text('Python'), findsOneWidget);
      expect(find.text('120 行'), findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'needle');
      await tester.pumpAndSettle();
      expect(find.text('1 / 2'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      final state = tester.state<CodeViewerState>(find.byType(CodeViewer));
      expect(state.lineCount, 120);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pumpAndSettle();
      expect(find.byTooltip('关闭自动换行（Alt+Z）'), findsOneWidget);
    });
  });

  group('演示模式端到端', () {
    Future<void> pumpFor(WidgetTester tester, int ms) async {
      for (var i = 0; i < ms ~/ 40; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    Future<void> enterDemo(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const AgentsApp());
      await pumpFor(tester, 600);
      await tester.tap(find.text('进入演示模式'));
      await waitForWorkspace(tester);
      if (find.byTooltip('稍后处理').evaluate().isNotEmpty) {
        await tester.tap(find.byTooltip('稍后处理'));
        await pumpFor(tester, 600);
      }
    }

    Future<void> leave(WidgetTester tester) async {
      final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
      await app.disconnect();
      await pumpFor(tester, 800);
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpFor(tester, 300);
    }

    EditableText composerField(WidgetTester tester) =>
        tester.widget<EditableText>(find.descendant(of: find.byType(TextField).last, matching: find.byType(EditableText)));

    testWidgets('输入路径逐级补全，@ 搜索整个项目', (tester) async {
      await enterDemo(tester);
      final field = find.byType(TextField).last;
      await tester.tap(field);
      await tester.enterText(field, '先看 src/sy');
      await pumpFor(tester, 400);
      expect(find.byType(PathSuggestPanel), findsOneWidget);
      expect(find.textContaining('file-sync · src/'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await pumpFor(tester, 300);
      expect(composerField(tester).controller.text, '先看 src/sync/');

      await tester.enterText(field, '先看 src/sync/re');
      await pumpFor(tester, 400);
      expect(find.text('retry.py', findRichText: true), findsWidgets);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpFor(tester, 300);
      expect(composerField(tester).controller.text, '先看 src/sync/retry.py ');
      expect(find.byType(PathSuggestPanel), findsNothing);

      await tester.enterText(field, '对照 @conftest');
      await pumpFor(tester, 500);
      expect(find.byType(PathSuggestPanel), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await pumpFor(tester, 300);
      expect(composerField(tester).controller.text, '对照 tests/conftest.py ');

      await tester.enterText(field, '再看 docs/');
      await pumpFor(tester, 400);
      expect(find.byType(PathSuggestPanel), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFor(tester, 300);
      expect(find.byType(PathSuggestPanel), findsNothing);
      expect(composerField(tester).controller.text, '再看 docs/', reason: 'Esc 只关闭列表，不清空草稿');
      await leave(tester);
    });

    testWidgets('Ctrl+P 搜索、浏览、预览并插入输入框', (tester) async {
      await enterDemo(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await pumpFor(tester, 800);
      expect(find.byType(FileFinderSheet), findsOneWidget);
      Finder inSheet(Finder f) => find.descendant(of: find.byType(FileFinderSheet), matching: f);
      expect(find.text('最近修改'), findsOneWidget);
      expect(inSheet(find.text('src', findRichText: true)), findsWidgets);

      // “最近修改”里 docs/retry-policy.md 的目录也叫 docs：点“全部文件”里的文件夹。
      await tester.tap(inSheet(find.text('docs', findRichText: true)).last);
      await pumpFor(tester, 500);
      expect(inSheet(find.text('retry-policy.md', findRichText: true)), findsOneWidget);

      await tester.enterText(find.descendant(of: find.byType(FileFinderSheet), matching: find.byType(TextField)), 'ledger');
      await pumpFor(tester, 600);
      expect(find.textContaining('个结果'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await pumpFor(tester, 100);

      await tester.enterText(find.descendant(of: find.byType(FileFinderSheet), matching: find.byType(TextField)), '');
      await pumpFor(tester, 400);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await pumpFor(tester, 600);
      expect(find.text('最近修改'), findsOneWidget, reason: 'Backspace 回到根目录');

      await tester.enterText(find.descendant(of: find.byType(FileFinderSheet), matching: find.byType(TextField)), 'retry.py');
      await pumpFor(tester, 600);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpFor(tester, 900);
      expect(find.byType(FilePreviewSheet), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFor(tester, 700);
      expect(find.byType(FilePreviewSheet), findsNothing);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await pumpFor(tester, 800);
      expect(find.byType(FileFinderSheet), findsNothing);
      expect(composerField(tester).controller.text, 'src/sync/retry.py ');
      await leave(tester);
    });
  });
}
