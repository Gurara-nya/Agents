import 'package:agents_client/app.dart';
import 'package:agents_client/data/models.dart';
import 'package:agents_client/data/remote_backend.dart';
import 'package:agents_client/state/app_controller.dart';
import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:agents_client/ui/chat/composer.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const url = String.fromEnvironment('AGENTS_QA_URL');
  const code = String.fromEnvironment('AGENTS_QA_CODE');

  testWidgets('Windows 本机配对、真实点名回复、主机管理和会议桌', (tester) async {
    Future<void> until(bool Function() ready, {int seconds = 45}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (!ready() && DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 120));
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      if (!ready()) {
        debugPrint(
          'Visible labels: ${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).whereType<String>().take(40).join(' | ')}',
        );
      }
      expect(ready(), isTrue);
    }

    debugPrint('UI: connection form');
    await tester.pumpWidget(const AgentsApp(host: url));
    await until(() => find.byKey(const ValueKey('connect.code')).evaluate().isNotEmpty);
    await tester.enterText(find.byKey(const ValueKey('connect.code')), code);
    await tester.tap(find.byKey(const ValueKey('connect.submit')));
    debugPrint('UI: pairing');
    await until(() => find.byType(WorkspaceShell).evaluate().isNotEmpty);
    final app = AppScope.read(tester.element(find.byType(WorkspaceShell)));
    expect(app.isDemo, isFalse);
    await until(() => app.roomController?.board != null);
    expect(app.room?.name, 'Windows UI QA');
    debugPrint('UI: host management');
    await tester.tap(find.byTooltip('主机管理').first);
    await until(() => find.text('运行环境').evaluate().isNotEmpty);
    await until(() => find.textContaining('codex-cli').evaluate().isNotEmpty);
    await tester.tap(find.byTooltip('关闭').last);
    await tester.pump(const Duration(milliseconds: 500));

    debugPrint('UI: sending to Sol');
    final marker = 'GUI-${DateTime.now().microsecondsSinceEpoch}';
    final composer=find.byType(Composer);
    await tester.tap(find.descendant(of:composer,matching:find.text('Sol')).first);
    final field=find.descendant(of:composer,matching:find.byType(TextField)).first;
    await tester.enterText(field,'回复且仅回复 $marker');
    await tester.pump(const Duration(milliseconds:250));
    await tester.tap(find.descendant(of:composer,matching:find.byTooltip('发送')).first);
    await until(
      () =>
          List.generate(
            app.roomController!.count,
            (i) => app.roomController!.newest(i).value,
          ).any(
            (m) =>
                m.authorId == 'sol' &&
                m.state == MessageState.done &&
                m.body.contains(marker),
          ),
    );
    expect(
      find.textContaining(marker, findRichText: true).evaluate().isNotEmpty,
      isTrue,
    );
    await app.roomController!.appendUserMinute(
      title: 'GUI 节点',
      bullets: [marker],
      triggerScribe: false,
    );
    await until(
      () => app.roomController!.minutes.any((m) => m.title == 'GUI 节点'),
    );
    expect(await app.remote!.exportMinutes(app.roomId!), contains(marker));
    expect(await RemoteBackend.hasSavedDevice(url), isTrue);
    await RemoteBackend.platform.invokeMethod<void>('forgetDeviceToken', {
      'host': Uri.parse(url).toString(),
    });
    await app.disconnect();
    await tester.pump(const Duration(seconds: 1));
  }, skip: url.isEmpty);
}
