import 'dart:math';

import '../core/fuzzy.dart';
import 'models.dart';

/// 演示模式的项目文件树：让路径补全、快速打开和文件浏览在没有主机时也能体验。
/// 目录来自成员目录名单（[dirs]），文件在这里登记：项目相对路径 → (字节数, 距现在的分钟数)。
const _demoFiles = <String, Map<String, (int, int)>>{
  'p-sync': {
    'README.md': (2140, 380),
    'pyproject.toml': (612, 2900),
    '.gitignore': (96, 9000),
    'CHANGELOG.md': (1320, 640),
    'src/sync/__init__.py': (88, 9000),
    'src/sync/retry.py': (854, 4),
    'src/sync/ledger.py': (1290, 9),
    'src/sync/upload.py': (2210, 180),
    'src/sync/rename.py': (930, 220),
    'src/sync/delete.py': (760, 260),
    'src/sync/transport/__init__.py': (40, 9000),
    'src/sync/transport/http.py': (3120, 1440),
    'src/sync/transport/websocket.py': (2780, 1500),
    'src/cli/__init__.py': (36, 9000),
    'src/cli/main.py': (1650, 3000),
    'tests/conftest.py': (720, 60),
    'tests/test_retry.py': (1010, 2),
    'tests/test_ledger.py': (840, 30),
    'tests/test_upload.py': (1530, 400),
    'tests/fixtures/flaky_server.py': (1980, 90),
    'tests/fixtures/sample.csv': (420, 4000),
    'docs/design.md': (5400, 700),
    'docs/retry-policy.md': (2300, 12),
    'docs/architecture.png': (182400, 5000),
    'docs/protocol.pdf': (240100, 8000),
    'scripts/simulate_drop_ack.py': (1880, 45),
    'scripts/release.ps1': (990, 10000),
  },
  'p-bench': {
    'README.md': (3200, 900),
    'server/pyproject.toml': (840, 4000),
    'server/room_server/__init__.py': (60, 9000),
    'server/room_server/http_api.py': (18400, 120),
    'server/room_server/scheduler.py': (9600, 300),
    'server/tests/test_http_api.py': (7200, 150),
    'client/pubspec.yaml': (700, 2000),
    'client/lib/main.dart': (1500, 600),
    'client/lib/app.dart': (7800, 420),
    'client/test/widget_test.dart': (2400, 480),
    'agy_acp/client.py': (6100, 5000),
    'docs/benchmark.md': (4100, 800),
  },
};

/// 演示项目里某个目录下的直接子项（目录在前）。[dirs] 是该项目的全部目录（项目相对路径）。
List<DirEntry> demoDirectoryEntries(String projectId, String path, Set<String> dirs, {String? type, String? query}) {
  final base = path.replaceAll(r'\', '/').split('/').where((s) => s.isNotEmpty).join('/');
  final prefix = base.isEmpty ? '' : '$base/';
  final q = query?.toLowerCase() ?? '';
  bool direct(String p) => p.startsWith(prefix) && p.length > prefix.length && !p.substring(prefix.length).contains('/');
  final out = <DirEntry>[
    if (type != 'file')
      for (final d in dirs.where(direct).toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase())))
        DirEntry(path: d, name: d.substring(prefix.length), previewKind: 'directory'),
    if (type != 'directory')
      for (final f in demoFiles(projectId).where((e) => direct(e.path)).toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase())))
        f,
  ];
  return q.isEmpty ? out : out.where((e) => e.name.toLowerCase().contains(q)).toList();
}

/// 演示项目的全部文件。
List<DirEntry> demoFiles(String projectId) {
  final now = DateTime.now();
  return [
    for (final MapEntry(key: path, value: (size, minutes)) in (_demoFiles[projectId] ?? const {}).entries)
      DirEntry(
        path: path,
        name: path.split('/').last,
        isDirectory: false,
        size: size,
        modifiedAt: now.subtract(Duration(minutes: minutes)),
        previewKind: _kindOf(path),
      ),
  ];
}

/// 与主机 `/files/search` 同样规则的演示搜索。
FileSearchResult demoSearch(String projectId, Set<String> dirs, String query, {String? path, String? type, int limit = 50}) {
  final base = (path ?? '').replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
  final all = <DirEntry>[
    if (type != 'file')
      for (final d in dirs) DirEntry(path: d, name: d.split('/').last, previewKind: 'directory'),
    if (type != 'directory') ...demoFiles(projectId),
  ].where((e) => base.isEmpty || e.path.toLowerCase().startsWith('${base.toLowerCase()}/')).toList();
  if (query.trim().isEmpty) {
    final files = all.where((e) => !e.isDirectory).toList()
      ..sort((a, b) => (b.modifiedAt ?? DateTime(0)).compareTo(a.modifiedAt ?? DateTime(0)));
    return FileSearchResult(query: query, path: base, recent: true, items: files.take(limit).toList(), total: files.length);
  }
  final scored = <(int, DirEntry)>[];
  for (final e in all) {
    final s = fuzzyQueryScore(e.path, e.name, query);
    if (s != null) scored.add((s, e));
  }
  scored.sort((a, b) {
    final c = b.$1.compareTo(a.$1);
    if (c != 0) return c;
    if (a.$2.isDirectory != b.$2.isDirectory) return a.$2.isDirectory ? 1 : -1;
    final l = a.$2.path.length.compareTo(b.$2.path.length);
    return l != 0 ? l : a.$2.path.compareTo(b.$2.path);
  });
  return FileSearchResult(
    query: query,
    path: base,
    items: [for (final s in scored.take(max(1, limit))) s.$2],
    total: scored.length,
  );
}

String _kindOf(String path) {
  final ext = path.contains('.') ? path.split('.').last.toLowerCase() : '';
  return switch (ext) {
    'md' => 'markdown',
    'png' || 'jpg' || 'jpeg' || 'gif' || 'webp' => 'image',
    'pdf' => 'pdf',
    'csv' || 'tsv' => 'table',
    'txt' || 'log' => 'text',
    _ => 'code',
  };
}
