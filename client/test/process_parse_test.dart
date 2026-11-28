import 'package:agents_client/data/models.dart';
import 'package:agents_client/state/process_parse.dart';
import 'package:flutter_test/flutter_test.dart';

ProcessStep step(
  String id, {
  String group = 'tools',
  String kind = 'tool',
  String title = '',
  Json attributes = const {},
  StepStatus status = StepStatus.done,
}) =>
    ProcessStep(id: id, group: group, kind: kind, title: title, status: status, attributes: attributes);

void main() {
  group('parseDiffFiles', () {
    test('git diff：多个文件、新建、删除、重命名', () {
      const text = '''diff --git a/src/a.py b/src/a.py
index 1..2 100644
--- a/src/a.py
+++ b/src/a.py
@@ -1,2 +1,3 @@
 x
-y
+y2
+z
diff --git a/new.txt b/new.txt
new file mode 100644
--- /dev/null
+++ b/new.txt
@@ -0,0 +1 @@
+hello
diff --git a/old.txt b/old.txt
deleted file mode 100644
--- a/old.txt
+++ /dev/null
@@ -1 +0,0 @@
-bye
diff --git a/x.md b/docs/x.md
similarity 90%
rename from x.md
rename to docs/x.md''';
      final files = parseDiffFiles(text);
      expect(files.map((f) => f.path), ['src/a.py', 'new.txt', 'old.txt', 'docs/x.md']);
      expect(files[0].kind, FileChangeKind.modify);
      expect((files[0].additions, files[0].deletions), (2, 1));
      expect(files[1].kind, FileChangeKind.add);
      expect(files[2].kind, FileChangeKind.delete);
      expect(files[3].kind, FileChangeKind.rename);
      expect(files[3].oldPath, 'x.md');
      expect(files[0].patch, contains('@@ -1,2 +1,3 @@'));
    });

    test('difflib（Agy）：--- / +++ 头，/dev/null 表示新建', () {
      const text = '''--- /dev/null
+++ tests/test_retry.py
@@ -0,0 +1,2 @@
+def test_a():
+    pass
--- src/sync/transport.py
+++ src/sync/transport.py
@@ -10,1 +10,1 @@
-    send()
+    send_with_retry()''';
      final files = parseDiffFiles(text);
      expect(files.map((f) => f.path), ['tests/test_retry.py', 'src/sync/transport.py']);
      expect(files[0].kind, FileChangeKind.add);
      expect(files[0].additions, 2);
      expect((files[1].additions, files[1].deletions), (1, 1));
    });

    test('Codex：“路径一行 + diff”逐个拼接；新建文件是原文', () {
      const text = '''src/sync/ledger.py
class WriteLedger:
    pass
src/sync/retry.py
@@ -3,2 +3,3 @@
 import time
-def send():
+def send_with_retry():
+    ledger = WriteLedger()''';
      final files = parseDiffFiles(text);
      expect(files.map((f) => f.path), ['src/sync/ledger.py', 'src/sync/retry.py']);
      expect(files[0].kind, FileChangeKind.add);
      expect(files[0].additions, 2);
      expect(files[0].patch, startsWith('@@ -0,0 +1,2 @@\n+class WriteLedger:'));
      expect(files[1].kind, FileChangeKind.modify);
      expect((files[1].additions, files[1].deletions), (2, 1));
    });

    test('没有文件头的纯 hunk：一个无名文件', () {
      final files = parseDiffFiles('@@ -1 +1 @@\n-a\n+b');
      expect(files, hasLength(1));
      expect(files.single.path, '');
      expect((files.single.additions, files.single.deletions), (1, 1));
    });

    test('结构化清单优先', () {
      final f = DiffFile.fromJson({'path': 'a/b.dart', 'kind': 'rename', 'oldPath': 'b.dart', 'additions': 3, 'deletions': 1});
      expect(f.kind, FileChangeKind.rename);
      expect(f.oldPath, 'b.dart');
      expect(f.name, 'b.dart');
    });
  });

  group('parseAnsi', () {
    test('颜色、加粗、重置，并合并同样式片段', () {
      final spans = parseAnsi('\x1B[32m3 passed\x1B[0m in \x1B[1;31m0.5s\x1B[0m');
      expect(spans.map((s) => s.text), ['3 passed', ' in ', '0.5s']);
      expect(spans[0].fg, 2);
      expect(spans[1].plain, isTrue);
      expect((spans[2].fg, spans[2].bold), (1, true));
    });

    test('亮色、256 色、真彩色与其他控制序列', () {
      final spans = parseAnsi('\x1B[92mok\x1B[38;5;196mred\x1B[38;2;1;2;3mrgb\x1B[2K\x1B]0;title\x07!');
      expect(spans[0].fg, 10);
      expect(spans[1].rgb, isNotNull);
      expect(spans[2].rgb, 0xFF010203);
      expect(stripAnsi('\x1B[92mok\x1B[38;5;196mred\x1B[2K\x1B]0;title\x07!'), 'okred!');
    });

    test('\\r 覆盖的进度行只保留最后一次', () {
      expect(stripAnsi('下载 10%\r下载 60%\r下载 100%\n完成'), '下载 100%\n完成');
    });
  });

  group('actionOf / usageOf / filesOf', () {
    test('命令、MCP 工具与读取路径', () {
      final cmd = actionOf(step('t1',
          title: 'pytest -q',
          attributes: {'toolKind': 'execute', 'cwd': r'D:\work', 'exitCode': 1, 'durationMs': 1200}))!;
      expect(cmd.isCommand, isTrue);
      expect(cmd.command, 'pytest -q');
      expect(cmd.failed, isTrue);
      final mcp = actionOf(step('t2', title: 'board_get', attributes: {'nativeType': 'mcpToolCall', 'server': 'roundtable', 'tool': 'board_get'}))!;
      expect(mcp.kind, ActionKind.mcp);
      final read = actionOf(step('t3', title: '读取', attributes: {'toolKind': 'read', 'locations': 'a.py\nb.py'}))!;
      expect(read.paths, ['a.py', 'b.py']);
      expect(actionOf(step('n1', group: 'progress', kind: 'narration')), isNull);
    });

    test('用量：token 与上下文', () {
      final u = usageOf([
        step('u1', group: 'usage', kind: 'tokens', attributes: {'inputTokens': 1000, 'outputTokens': 200, 'totalTokens': 1200}),
        step('u2', group: 'usage', kind: 'context', attributes: {'used': 50, 'size': 200}),
        step('u3', group: 'usage', kind: 'response', attributes: {'characters': 88}),
      ]);
      expect(u.tokens, 1200);
      expect(u.contextRatio, 0.25);
      expect(u.responseChars, 88);
      expect(usageOf(const []).isEmpty, isTrue);
    });

    test('文件汇总：变更（解析 diff）+ 读取路径，改过的排前面', () {
      final steps = [
        step('r1', title: '读取', attributes: {'toolKind': 'read', 'path': 'src/sync/transport.py'}),
        step('c1', group: 'changes', kind: 'diff'),
        step('e1', title: '修改', attributes: {'toolKind': 'edit', 'path': r'src\sync\retry.py'}),
      ];
      final files = filesOf(steps, (id) => id == 'c1' ? 'src/sync/retry.py\n@@ -1 +1,2 @@\n-a\n+b\n+c' : null);
      expect(files.map((f) => f.path), ['src/sync/retry.py', 'src/sync/transport.py']);
      final retry = files.first;
      expect(retry.ops, containsAll([FileOp.edit]));
      expect((retry.additions, retry.deletions), (2, 1));
      expect(retry.patches, hasLength(1));
      expect(files.last.ops, {FileOp.read});
    });

    test('Codex 修改文件工具：正文里拆出路径；已被变更分组覆盖的文件不重复计行', () {
      final steps = [
        step('e1', title: '修改文件', attributes: {'toolKind': 'edit', 'nativeType': 'fileChange'}),
        step('c1', group: 'changes', kind: 'diff'),
      ];
      final text = {
        'e1': 'src/a.py\n@@ -1 +1 @@\n-x\n+y\nsrc/b.py\n@@ -1 +1,2 @@\n-p\n+q\n+r',
        'c1': 'diff --git a/src/a.py b/src/a.py\n--- a/src/a.py\n+++ b/src/a.py\n@@ -1 +1 @@\n-x\n+y',
      };
      final files = filesOf(steps, (id) => text[id]);
      final a = files.firstWhere((f) => f.path == 'src/a.py');
      final b = files.firstWhere((f) => f.path == 'src/b.py');
      expect((a.additions, a.deletions, a.patches.length), (1, 1, 1));
      expect((b.additions, b.deletions), (2, 1));
    });
  });
}
