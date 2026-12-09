import 'package:agents_client/app.dart';
import 'package:agents_client/data/autocomplete_models.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/ui/chat/composer.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'workspace_test_support.dart';

void main() {
  Future<void> pumpFor(WidgetTester tester, Duration d) async {
    final steps = d.inMilliseconds ~/ 50;
    for (var i = 0; i < steps; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  group('Autocomplete models & helpers', () {
    test('takeNextWordChunk splits CJK and English smoothly', () {
      expect(takeNextWordChunk('检查一下当前补丁'), '检查一下');
      expect(takeNextWordChunk('review the retry patch'), 'review ');
      expect(takeNextWordChunk('src/sync/retry.py 边界'), 'src/sync/retry.py ');
      expect(takeNextWordChunk(''), '');
    });

    test('settings and stats JSON parsing clamps ranges cleanly', () {
      final s = AutocompleteSettings.fromJson({
        'etag': '"ac-9"',
        'revision': 9,
        'enabled': true,
        'provider': 'gemini',
        'style': 'prompt_enhance',
        'debounceMs': 5000,
        'minChars': 0,
        'temperature': 9.9,
        'contextTurns': 99,
      });
      expect(s.provider, AutocompleteProviderId.gemini);
      expect(s.style, AutocompleteStyle.promptEnhance);
      expect(s.debounceMs, 1200);
      expect(s.minChars, 1);
      expect(s.temperature, 1.2);
      expect(s.contextTurns, 16);

      final st = AutocompleteStats.fromJson({
        'predictions': 20,
        'accepts': 10,
        'partialAccepts': 2,
        'totalAccepts': 12,
        'acceptRate': 60.0,
        'avgLatencyMs': 240,
        'charsAccepted': 320,
        'byProvider': {'openai': 15, 'gemini': 5},
      });
      expect(st.acceptRate, 60.0);
      expect(st.byProvider['openai'], 15);
    });
  });

  testWidgets('行内灰字补全、Tab 采纳与设置页 Tab 补全/统计面板完整流', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const AgentsApp(demo: true));
    await waitForWorkspace(tester);
    expect(find.byType(WorkspaceShell), findsOneWidget);

    if (find.text('稍后处理').evaluate().isNotEmpty) {
      await tester.tap(find.text('稍后处理'));
      await pumpFor(tester, const Duration(milliseconds: 500));
    }

    // 1. 在聊天输入框输入前缀，触发后端防抖预测并显示行内灰字与微状态条
    final composerField = find.byType(TextField).first;
    await tester.tap(composerField);
    await tester.enterText(composerField, '帮我');
    await pumpFor(tester, const Duration(milliseconds: 700));

    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
    expect(app.autocomplete.hasSuggestion, isTrue);
    expect(find.text('采纳'), findsOneWidget);

    // 2. 按 Tab 整段采纳
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await pumpFor(tester, const Duration(milliseconds: 300));
    final fieldWidget = tester.widget<TextField>(composerField);
    expect(fieldWidget.controller!.text.length, greaterThan('帮我'.length));

    // 3. @ 提及优先于 Tab 补全
    await tester.enterText(composerField, '@A');
    await pumpFor(tester, const Duration(milliseconds: 200));
    expect(find.text('@Astra'), findsWidgets);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await pumpFor(tester, const Duration(milliseconds: 200));
    expect(fieldWidget.controller!.text, contains('@Astra '));

    // 4. 点击输入框里的补全图标直接进入「设置 → Tab 补全」
    await tester.tap(find.byIcon(Icons.auto_awesome_rounded));
    await pumpFor(tester, const Duration(milliseconds: 600));
    expect(find.text('行内 Tab 智能补全'), findsOneWidget);
    expect(find.text('拉取官方模型列表'), findsOneWidget);

    // 拉取模型 + 测试连接 + 保存配置
    await tester.tap(find.text('拉取官方模型列表'));
    await pumpFor(tester, const Duration(milliseconds: 400));
    expect(find.textContaining('已从官方接口拉取'), findsOneWidget);

    await tester.tap(find.text('测试连通与补全样例'));
    await pumpFor(tester, const Duration(milliseconds: 400));
    expect(find.textContaining('样例预览：'), findsOneWidget);

    await tester.ensureVisible(find.text('保存补全配置'));
    await pumpFor(tester, const Duration(milliseconds: 200));
    await tester.tap(find.text('保存补全配置'));
    await pumpFor(tester, const Duration(milliseconds: 400));
    expect(find.textContaining('已保存到主机后端'), findsOneWidget);

    // 5. 切到「统计」与「常规」页签验证无溢出
    await tester.tap(find.text('统计'));
    await pumpFor(tester, const Duration(milliseconds: 500));
    expect(find.text('采纳率'), findsOneWidget);
    expect(find.text('节省字符'), findsOneWidget);

    await tester.tap(find.text('常规'));
    await pumpFor(tester, const Duration(milliseconds: 500));
    expect(find.text('补全动画'), findsOneWidget);
    expect(find.text('整段采纳'), findsOneWidget);
    expect(find.text('逐词采纳'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭').last);
    await pumpFor(tester, const Duration(milliseconds: 400));

    await app.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(tester, const Duration(milliseconds: 300));
  });

  testWidgets('输入时底部补全状态行高度固定，输入区不随预测上下跳动', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const AgentsApp(demo: true));
    await waitForWorkspace(tester);
    if (find.text('稍后处理').evaluate().isNotEmpty) {
      await tester.tap(find.text('稍后处理'));
      await pumpFor(tester, const Duration(milliseconds: 500));
    }
    final composer = find.byType(Composer).first;
    final field = find.descendant(of: composer, matching: find.byType(TextField)).first;
    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));

    // 空闲时状态行已在，并承担“Enter 发送”的提示。
    expect(find.textContaining('Enter 发送 · Shift+Enter 换行'), findsOneWidget);
    final idle = tester.getSize(composer).height;

    final heights = <String, double>{};
    await tester.tap(field);
    await tester.enterText(field, '帮我');
    await tester.pump(const Duration(milliseconds: 50));
    heights['防抖中'] = tester.getSize(composer).height;
    await pumpFor(tester, const Duration(milliseconds: 700));
    expect(app.autocomplete.hasSuggestion, isTrue);
    heights['出建议'] = tester.getSize(composer).height;
    await tester.enterText(field, '帮我看');
    await tester.pump(const Duration(milliseconds: 50));
    heights['建议清空'] = tester.getSize(composer).height;
    await pumpFor(tester, const Duration(milliseconds: 700));
    heights['再次出建议'] = tester.getSize(composer).height;
    for (final entry in heights.entries) {
      expect(entry.value, idle, reason: '${entry.key}时输入区高度变了');
    }

    await app.disconnect();
    await pumpFor(tester, const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFor(tester, const Duration(milliseconds: 300));
  });
}
