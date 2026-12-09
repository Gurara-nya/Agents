// UI 审计工具（不进 CI）：用真实字体渲染演示模式的各个页面并截图，同时收集布局溢出与被截断的文字。
// 运行：flutter test test_audit/ui_audit_test.dart   截图与报告输出到 test_audit/shots/（不进 git）。
// 只跑一组：AUDIT_ONLY=d|l|t|p|f|v（桌面 / 浅色 / 平板 / 手机 / 文件功能 / 预览）。
// 字体：Windows 上读系统的 Noto Sans SC 与 Cascadia Mono，图标字体取自 Flutter SDK；找不到时用测试字体（方块字）。
import 'dart:async';
import 'dart:io';

import 'package:agents_client/app.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:agents_client/ui/sheets/file_preview_sheet.dart';
import 'package:agents_client/ui/sheets/whats_new_sheet.dart';
import 'package:agents_client/ui/sheets/file_finder_sheet.dart';
import 'package:agents_client/ui/widgets/toast.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _rootKey = ValueKey('audit-root');
final _issues = <String>[];
final _trunc = <String, Set<String>>{};
String _where = '';
String _tag = '';
final _only = Platform.environment['AUDIT_ONLY'];


/// Flutter SDK 自带的 Material Icons 字体：flutter_tester 在 bin/cache/artifacts/engine/<平台>/ 下。
String _materialIcons() {
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root != null) return '$root/bin/cache/artifacts/material_fonts/materialicons-regular.otf';
  final engine = File(Platform.resolvedExecutable).parent.parent.parent;
  return '${engine.path}/material_fonts/materialicons-regular.otf';
}

Future<void> _font(String family, List<String> files) async {
  final loader = FontLoader(family);
  for (final f in files) {
    final file = File(f);
    if (!file.existsSync()) continue;
    loader.addFont(Future.value(ByteData.sublistView(file.readAsBytesSync())));
  }
  await loader.load();
}

Future<void> _pumpFor(WidgetTester t, int ms) async {
  for (var i = 0; i < ms ~/ 40; i++) {
    await t.pump(const Duration(milliseconds: 40));
  }
}

final _appClasses = <String>{};

void _loadAppClasses() {
  if (_appClasses.isNotEmpty) return;
  final re = RegExp(r'^class\s+(\w+)', multiLine: true);
  for (final f in Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
    for (final m in re.allMatches(f.readAsStringSync())) {
      _appClasses.add(m.group(1)!);
    }
  }
}

String _ownerOf(RenderObject o) {
  final creator = o.debugCreator;
  if (creator is! DebugCreator) return '?';
  final names = <String>[];
  creator.element.visitAncestorElements((e) {
    final n = e.widget.runtimeType.toString().replaceAll(RegExp(r'<.*>'), '');
    if (_appClasses.contains(n) && !names.contains(n)) names.add(n);
    return names.length < 2;
  });
  return names.isEmpty ? '?' : names.join(' < ');
}

void _scanTruncation(WidgetTester t) {
  void visit(RenderObject o) {
    if (o is RenderParagraph && o.attached && o.hasSize && o.didExceedMaxLines) {
      final text = o.text.toPlainText().replaceAll('\n', '⏎').trim();
      if (text.isNotEmpty) {
        final shown = text.length > 70 ? '${text.substring(0, 70)}…' : text;
        _trunc.putIfAbsent('$_tag ${_ownerOf(o)}', () => <String>{}).add('「$shown」 w=${o.size.width.toStringAsFixed(0)} @$_where');
      }
    }
    o.visitChildren(visit);
  }
  for (final view in t.binding.renderViews) {
    visit(view);
  }
}

Future<void> _shot(WidgetTester t, String name) async {
  _where = name;
  await _pumpFor(t, 400);
  _scanTruncation(t);
  await expectLater(find.byKey(_rootKey), matchesGoldenFile('shots/$name.png'));
}

Future<bool> _tapText(WidgetTester t, String text, {int ms = 700, bool last = false}) async {
  final f = find.text(text);
  if (f.evaluate().isEmpty) {
    _issues.add('[$_tag/$_where] 找不到文字「$text」');
    return false;
  }
  await t.tap(last ? f.last : f.first, warnIfMissed: false);
  await _pumpFor(t, ms);
  return true;
}

Future<bool> _tapContains(WidgetTester t, String text, {int ms = 700}) async {
  final f = find.textContaining(text);
  if (f.evaluate().isEmpty) {
    _issues.add('[$_tag/$_where] 找不到包含「$text」的文字');
    return false;
  }
  await t.tap(f.first, warnIfMissed: false);
  await _pumpFor(t, ms);
  return true;
}

Future<bool> _tapTip(WidgetTester t, String tip, {int ms = 700}) async {
  final f = find.byWidgetPredicate((w) => w is Tooltip && (w.message ?? '').startsWith(tip));
  if (f.evaluate().isEmpty) {
    _issues.add('[$_tag/$_where] 找不到提示「$tip」');
    return false;
  }
  await t.tap(f.first, warnIfMissed: false);
  await _pumpFor(t, ms);
  return true;
}

Future<void> _escape(WidgetTester t) async {
  await t.sendKeyEvent(LogicalKeyboardKey.escape);
  await _pumpFor(t, 600);
}

Future<void> _back(WidgetTester t) async {
  final nav = find.byType(Navigator);
  if (nav.evaluate().isNotEmpty) {
    final state = t.state<NavigatorState>(nav.last);
    if (state.canPop()) {
      state.pop();
      await _pumpFor(t, 600);
      return;
    }
  }
  await _escape(t);
}

void main() {
  autoUpdateGoldenFiles = true;
  setUpAll(() async {
    _loadAppClasses();
    final windows = (Platform.environment['WINDIR'] ?? 'C:/Windows').replaceAll(String.fromCharCode(92), '/');
    final sans = ['$windows/Fonts/NotoSansSC-VF.ttf', '$windows/Fonts/msyh.ttf', '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc'];
    for (final family in ['Noto Sans SC', 'Microsoft YaHei UI', 'Roboto']) {
      await _font(family, sans);
    }
    await _font('Cascadia Mono', ['$windows/Fonts/CascadiaMono.ttf', '$windows/Fonts/consola.ttf']);
    await _font('MaterialIcons', [_materialIcons()]);
  });

  Future<void> run(WidgetTester t, Size size, String tag, Future<void> Function(WidgetTester) script,
      {ThemeMode theme = ThemeMode.dark}) async {
    _tag = tag;
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    final original = FlutterError.onError;
    FlutterError.onError = (details) {
      final text = details.toString();
      final first = details.exceptionAsString().split('\n').first;
      final loc = RegExp(r'(lib/[^\s:]+\.dart:\d+)').allMatches(text).map((m) => m.group(1)).toSet().take(3).join(' · ');
      _issues.add('[$tag/$_where] $first  $loc');
    };
    try {
      await t.pumpWidget(RepaintBoundary(key: _rootKey, child: AgentsApp(themeMode: theme)));
      await _pumpFor(t, 800);
      _where = 'connect';
      await _shot(t, '$tag-00-connect');
      await t.tap(find.text('进入演示模式'));
      final ws = find.byType(WorkspaceShell);
      for (var i = 0; i < 250 && ws.evaluate().isEmpty; i++) {
        await t.pump(const Duration(milliseconds: 40));
      }
      await _pumpFor(t, 1200);
      if (find.byTooltip('稍后处理').evaluate().isNotEmpty) {
        await t.tap(find.byTooltip('稍后处理'));
        await _pumpFor(t, 700);
      }
      await script(t);
      final app = AppScope.read(t.element(find.byType(WorkspaceShell)));
      await app.disconnect();
      await _pumpFor(t, 600);
      await t.pumpWidget(const SizedBox.shrink());
      await _pumpFor(t, 300);
    } finally {
      FlutterError.onError = original;
    }
  }

  Future<void> wide(WidgetTester t, String p) async {
    await _shot(t, '$p-01-timeline');
    await _tapText(t, '流程图');
    await _shot(t, '$p-02-flow');
    await _tapText(t, '指挥台');
    await _shot(t, '$p-03-orchestrator');
    await _tapText(t, '时间线');
    await _tapText(t, '纪要');
    await _shot(t, '$p-04-minutes');
    await _tapText(t, '产物');
    await _shot(t, '$p-05-artifacts');
    await _tapText(t, '审批');
    await _shot(t, '$p-06-approvals');
    await _tapText(t, '任务');
    await _tapTip(t, '设置');
    await _shot(t, '$p-07-settings');
    for (final (i, tab) in ['输入补全', '统计', '主机状态', '用量', '自动化', '连接'].indexed) {
      if (await _tapText(t, tab, last: true)) await _shot(t, '$p-07${String.fromCharCode(97 + i)}-settings-$tab');
    }
    await _escape(t);
    await _tapTip(t, '成员与工作目录');
    await _shot(t, '$p-09-members');
    await _escape(t);
    await _tapTip(t, '邀请成员到本桌');
    await _shot(t, '$p-09b-invite');
    await _escape(t);
    await _tapTip(t, '搜索本圆桌');
    await _shot(t, '$p-10-search');
    await _escape(t);
    await _tapTip(t, '待处理');
    await _shot(t, '$p-11-attention');
    await _escape(t);
    await _tapTip(t, '新建专题圆桌');
    await _shot(t, '$p-12-newroom');
    await _escape(t);
    await _tapText(t, 'file-sync');
    await _shot(t, '$p-13-projects');
    await _escape(t);
    await _tapText(t, 'Astra');
    await _shot(t, '$p-14-agent');
    await _back(t);
    await _tapText(t, '指挥者');
    await _shot(t, '$p-14b-orchestrator-agent');
    await _back(t);
    await _tapTip(t, '完整过程');
    await _shot(t, '$p-15-turn');
    await _back(t);
    await _tapContains(t, 'src/sync/retry.py');
    await _shot(t, '$p-16-preview');
    await _back(t);
    await _tapText(t, '断点续传评审');
    await _shot(t, '$p-17-room2');
    await _tapText(t, '发布检查清单');
    await _shot(t, '$p-18-room3');
  }

  if (_only == null || _only == 'd') {
    testWidgets('desktop 1440x900', (t) async {
      await run(t, const Size(1440, 900), 'd', (t) => wide(t, 'd'));
    });
  }

  if (_only == null || _only == 'l') {
    testWidgets('light 1280x800', (t) async {
      await run(t, const Size(1280, 800), 'l', (t) => wide(t, 'l'), theme: ThemeMode.light);
    });
  }

  if (_only == null || _only == 't') {
    testWidgets('tablet 1000x760', (t) async {
      await run(t, const Size(1000, 760), 't', (t) async {
        await _shot(t, 't-01-timeline');
        await _tapText(t, '流程图');
        await _shot(t, 't-02-flow');
        await _tapText(t, '指挥台');
        await _shot(t, 't-03-orchestrator');
        await _tapText(t, '时间线');
        await _tapTip(t, '设置');
        await _shot(t, 't-07-settings');
        await _escape(t);
        await _tapTip(t, '待处理');
        await _shot(t, 't-11-attention');
        await _escape(t);
        await _tapText(t, 'Astra');
        await _shot(t, 't-14-agent');
        await _back(t);
      });
    });
  }

  if (_only == null || _only == 'p') {
    testWidgets('phone 390x844', (t) async {
      await run(t, const Size(390, 844), 'p', (t) async {
        await _shot(t, 'p-01-rooms');
        await _tapText(t, '重试机制设计');
        await _shot(t, 'p-02-chat');
        await _tapTip(t, '切换视图');
        await _shot(t, 'p-03-viewswitch');
        await _escape(t);
        await _tapTip(t, '视图选项');
        await _shot(t, 'p-04-viewopts');
        await _escape(t);
        await _tapTip(t, '待处理');
        await _shot(t, 'p-05-attention');
        await _back(t);
        await _tapTip(t, '完整过程');
        await _shot(t, 'p-06-turn');
        await _back(t);
        await _tapContains(t, 'src/sync/retry.py');
        await _shot(t, 'p-07-preview');
        await _back(t);
      });
    });
  }

  if (_only == 'f') {
    testWidgets('files 1440x900', (t) async {
      await run(t, const Size(1440, 900), 'f', (t) async {
        final field = find.byType(TextField).last;
        await t.tap(field);
        await t.enterText(field, '请看 src/sy');
        await _pumpFor(t, 600);
        await _shot(t, 'f-01-path');
        await t.enterText(field, '请看 src/sync/');
        await _pumpFor(t, 600);
        await _shot(t, 'f-02-path-dir');
        await t.enterText(field, '对照 @test');
        await _pumpFor(t, 700);
        await _shot(t, 'f-03-fuzzy');
        await t.enterText(field, '');
        await _pumpFor(t, 300);
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.keyP);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _pumpFor(t, 900);
        await _shot(t, 'f-04-finder');
        await t.enterText(find.descendant(of: find.byType(FileFinderSheet), matching: find.byType(TextField)), 'retry');
        await _pumpFor(t, 700);
        await _shot(t, 'f-05-finder-search');
        await _escape(t);
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.slash);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _pumpFor(t, 900);
        await _shot(t, 'f-06-shortcuts');
        await _escape(t);
        final ctx = t.element(find.byType(WorkspaceShell));
        unawaited(showWhatsNewSheet(ctx));
        await _pumpFor(t, 900);
        await _shot(t, 'f-07-whatsnew');
        await _escape(t);
        showToast(ctx, '已复制路径：src/sync/retry.py');
        await _pumpFor(t, 600);
        await _shot(t, 'f-08-toast');
        showToast(ctx, '下载失败：连接已断开');
        await _pumpFor(t, 600);
        await _shot(t, 'f-09-toast-error');
      });
    });
    testWidgets('files phone', (t) async {
      await run(t, const Size(390, 844), 'fp', (t) async {
        await _tapText(t, '重试机制设计');
        final field = find.byType(TextField).last;
        await t.tap(field);
        await t.enterText(field, '请看 src/sy');
        await _pumpFor(t, 600);
        await _shot(t, 'fp-01-path');
        await t.enterText(field, '');
        await _pumpFor(t, 300);
        await _tapTip(t, '视图选项');
        await _tapText(t, '项目文件…');
        await _pumpFor(t, 600);
        await _shot(t, 'fp-02-finder');
        await _back(t);
      });
    });
  }

  if (_only == 'v') {
    testWidgets('preview 1440x900', (t) async {
      await run(t, const Size(1440, 900), 'v', (t) async {
        final ctx = t.element(find.byType(WorkspaceShell));
        for (final (i, path) in ['src/sync/retry.py', 'README.md', 'tests/test_retry.py'].indexed) {
          unawaited(showFilePreviewSheet(ctx, PreviewTarget.projectFile(projectId: 'p-sync', path: path, line: i == 2 ? 12 : null)));
          await _pumpFor(t, 900);
          await _shot(t, 'v-0$i-preview');
          await _back(t);
        }
      });
    });
  }

  tearDownAll(() {
    final out = File('test_audit/shots/issues.txt');
    out.parent.createSync(recursive: true);
    final b = StringBuffer()
      ..writeln('# 溢出与导航问题 (${_issues.length})')
      ..writeAll(_issues, '\n')
      ..writeln()
      ..writeln()
      ..writeln('# 被截断的文字（按所属组件，${_trunc.length} 处）');
    final keys = _trunc.keys.toList()..sort();
    for (final k in keys) {
      b.writeln('## $k');
      for (final v in _trunc[k]!.take(6)) {
        b.writeln('   $v');
      }
      if (_trunc[k]!.length > 6) b.writeln('   …另 ${_trunc[k]!.length - 6} 处');
    }
    out.writeAsStringSync(b.toString());
    debugPrint('issues=${_issues.length} truncationOwners=${_trunc.length}');
  });
}
