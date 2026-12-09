import 'package:agents_client/ui/shell/workspace_shell.dart';
import 'package:flutter_test/flutter_test.dart';

/// The production connection screen waits for the room and its visible completion animation.
Future<void> waitForWorkspace(WidgetTester tester) async {
  final workspace = find.byType(WorkspaceShell);
  for (var i = 0; i < 200 && workspace.evaluate().isEmpty; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
  expect(workspace, findsOneWidget);
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}
