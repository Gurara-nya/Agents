import 'package:flutter/foundation.dart';

import '../data/models.dart';

/// 工作过程的解析：多文件差异、终端颜色、命令与文件操作、用量。
///
/// 宿主现有的格式：
/// * Codex 文件变更是“路径一行 + 该文件的 diff”逐个拼接；新建文件的 diff 是原文（没有 +/- 前缀）；
/// * Agy 的变更由 difflib 生成，带 `--- 路径` / `+++ 路径` 头；
/// * 工作树差异是 git diff（`diff --git a/x b/x`）。
/// 宿主补充结构化的 `attributes.files` 后优先使用它（见 docs/backend-handoff）。

// ---------------------------------------------------------------------------
// 差异
// ---------------------------------------------------------------------------

enum FileChangeKind { add, modify, delete, rename }

extension FileChangeKindLabel on FileChangeKind {
  String get label => switch (this) {
        FileChangeKind.add => '新建',
        FileChangeKind.modify => '修改',
        FileChangeKind.delete => '删除',
        FileChangeKind.rename => '重命名',
      };
}

/// 一个文件的改动：路径、类型、增删行数，以及这一段的统一 diff（可直接交给 DiffView）。
@immutable
class DiffFile {
  const DiffFile({
    required this.path,
    this.oldPath,
    this.kind = FileChangeKind.modify,
    this.additions = 0,
    this.deletions = 0,
    this.patch = '',
  });

  final String path;
  final String? oldPath;
  final FileChangeKind kind;
  final int additions;
  final int deletions;
  final String patch;

  String get name => path.split(RegExp(r'[\\/]')).last;

  /// 结构化的文件清单（宿主补充后的 `attributes.files` 项）。
  factory DiffFile.fromJson(Json j) => DiffFile(
        path: j['path'] as String? ?? '',
        oldPath: (j['oldPath'] ?? j['movePath']) as String?,
        kind: switch (j['kind']) {
          'add' || 'create' || 'added' => FileChangeKind.add,
          'delete' || 'deleted' || 'remove' => FileChangeKind.delete,
          'rename' || 'move' || 'renamed' => FileChangeKind.rename,
          _ => FileChangeKind.modify,
        },
        additions: (j['additions'] as num?)?.toInt() ?? 0,
        deletions: (j['deletions'] as num?)?.toInt() ?? 0,
        patch: j['diff'] as String? ?? j['patch'] as String? ?? '',
      );
}

class _FileBuilder {
  _FileBuilder(this.path, {this.oldPath});
  String path;
  String? oldPath;
  FileChangeKind kind = FileChangeKind.modify;
  int additions = 0;
  int deletions = 0;
  bool raw = false;
  final lines = <String>[];

  DiffFile build() {
    var patch = lines.join('\n');
    if (raw) {
      // Codex 新建文件给的是原文：转成一段“全部新增”的 diff。
      final body = List.of(lines);
      while (body.isNotEmpty && body.last.isEmpty) {
        body.removeLast();
      }
      additions = body.length;
      patch = '@@ -0,0 +1,${body.length} @@\n${body.map((l) => '+$l').join('\n')}';
    }
    return DiffFile(
      path: path,
      oldPath: oldPath,
      kind: kind,
      additions: additions,
      deletions: deletions,
      patch: patch,
    );
  }
}

final _gitHeader = RegExp(r'^diff --git a/(.+?) b/(.+)$');
final _pathLike = RegExp(r'^(?:[A-Za-z]:)?[\w.@~-]*(?:[\\/][\w.@~ -]+)*\.?[\w-]*$');

bool _isDiffLine(String l) =>
    l.startsWith('@@') ||
    l.startsWith('+') ||
    l.startsWith('-') ||
    l.startsWith(' ') ||
    l.startsWith(r'\') ||
    l.startsWith('diff ') ||
    l.startsWith('index ') ||
    l.startsWith('new file mode') ||
    l.startsWith('deleted file mode') ||
    l.startsWith('rename ') ||
    l.startsWith('similarity ') ||
    l.startsWith('old mode') ||
    l.startsWith('new mode');

bool _looksLikePath(String l) {
  final t = l.trim();
  if (t.isEmpty || t.length > 300 || _isDiffLine(l)) return false;
  if (!(t.contains('/') || t.contains(r'\') || t.contains('.'))) return false;
  if (t.contains('  ') || t.endsWith(':') || t.endsWith('。')) return false;
  return _pathLike.hasMatch(t);
}

String _stripPrefix(String p) {
  final t = p.trim().split('\t').first;
  if (t.startsWith('a/') || t.startsWith('b/')) return t.substring(2);
  return t;
}

/// 把一段（可能包含多个文件的）差异文本拆成逐文件的改动。
List<DiffFile> parseDiffFiles(String text) {
  final files = <_FileBuilder>[];
  _FileBuilder? cur;
  final lines = text.replaceAll('\r\n', '\n').split('\n');
  for (var i = 0; i < lines.length; i++) {
    final l = lines[i];
    final next = i + 1 < lines.length ? lines[i + 1] : null;

    // git diff 头
    final g = _gitHeader.firstMatch(l);
    if (g != null) {
      cur = _FileBuilder(g.group(2)!, oldPath: g.group(1));
      files.add(cur);
      continue;
    }
    // --- / +++ 头（difflib、git）
    if (l.startsWith('--- ') && next != null && next.startsWith('+++ ')) {
      final from = _stripPrefix(l.substring(4));
      final to = _stripPrefix(next.substring(4));
      final sameGitFile = cur != null && cur.lines.isEmpty && cur.additions == 0 && cur.deletions == 0;
      if (!sameGitFile) {
        cur = _FileBuilder(to == '/dev/null' ? from : to);
        files.add(cur);
      }
      if (from == '/dev/null') cur.kind = FileChangeKind.add;
      if (to == '/dev/null') {
        cur.kind = FileChangeKind.delete;
        cur.path = from;
      } else if (from != '/dev/null' && from != to && cur.kind == FileChangeKind.modify) {
        cur.kind = FileChangeKind.rename;
        cur.oldPath = from;
        cur.path = to;
      }
      i++; // 跳过 +++ 行
      continue;
    }
    if (cur != null && cur.lines.isEmpty) {
      if (l.startsWith('new file mode')) {
        cur.kind = FileChangeKind.add;
        continue;
      }
      if (l.startsWith('deleted file mode')) {
        cur.kind = FileChangeKind.delete;
        continue;
      }
      if (l.startsWith('rename from ')) {
        cur.kind = FileChangeKind.rename;
        cur.oldPath = l.substring(12).trim();
        continue;
      }
      if (l.startsWith('rename to ') || l.startsWith('index ') || l.startsWith('similarity ') || l.startsWith('old mode') || l.startsWith('new mode')) {
        continue;
      }
    }
    // Codex：“路径一行 + diff”。后面紧跟 @@ 的路径行一定是文件头；第一行若像路径也视为文件头（新建文件给原文）。
    if (_looksLikePath(l) && (next?.startsWith('@@') == true || (files.isEmpty && cur == null))) {
      cur = _FileBuilder(l.trim());
      if (next?.startsWith('@@') != true) {
        cur
          ..raw = true
          ..kind = FileChangeKind.add;
      }
      files.add(cur);
      continue;
    }
    if (cur == null) {
      if (l.trim().isEmpty) continue;
      cur = _FileBuilder('');
      files.add(cur);
    }
    if (cur.raw) {
      // 原文模式下，遇到“路径 + @@”说明下一个文件开始了（上面已处理）；其余行都是内容。
      cur.lines.add(l);
      continue;
    }
    if (l.startsWith('+') && !l.startsWith('+++')) cur.additions++;
    if (l.startsWith('-') && !l.startsWith('---')) cur.deletions++;
    cur.lines.add(l);
  }
  return [
    for (final f in files)
      if (f.path.isNotEmpty || f.lines.any((l) => l.trim().isNotEmpty)) f.build(),
  ];
}

// ---------------------------------------------------------------------------
// 终端颜色（ANSI SGR）
// ---------------------------------------------------------------------------

/// 一段带样式的终端输出。fg 为 0–15 的基础色；rgb 为 0xFFRRGGBB 真彩色。
@immutable
class AnsiSpan {
  const AnsiSpan(this.text, {this.fg, this.rgb, this.bold = false, this.dim = false, this.underline = false});
  final String text;
  final int? fg;
  final int? rgb;
  final bool bold;
  final bool dim;
  final bool underline;

  bool get plain => fg == null && rgb == null && !bold && !dim && !underline;
}

final _csi = RegExp(r'\x1B\[([0-9;?]*)([A-Za-z])');
final _osc = RegExp(r'\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)');

/// 解析 SGR 颜色并去掉其余控制序列；`\r` 覆盖的进度行只保留最后一次输出。
List<AnsiSpan> parseAnsi(String input) {
  final text = input
      .replaceAll(_osc, '')
      .replaceAll('\r\n', '\n')
      .split('\n')
      .map((line) => line.contains('\r') ? line.split('\r').lastWhere((s) => s.isNotEmpty, orElse: () => '') : line)
      .join('\n');
  final out = <AnsiSpan>[];
  int? fg;
  int? rgb;
  var bold = false, dim = false, underline = false;
  var pos = 0;
  void emit(String s) {
    if (s.isEmpty) return;
    final last = out.isEmpty ? null : out.last;
    if (last != null && last.fg == fg && last.rgb == rgb && last.bold == bold && last.dim == dim && last.underline == underline) {
      out[out.length - 1] = AnsiSpan(last.text + s, fg: fg, rgb: rgb, bold: bold, dim: dim, underline: underline);
    } else {
      out.add(AnsiSpan(s, fg: fg, rgb: rgb, bold: bold, dim: dim, underline: underline));
    }
  }

  for (final m in _csi.allMatches(text)) {
    emit(text.substring(pos, m.start));
    pos = m.end;
    if (m.group(2) != 'm') continue;
    final codes = (m.group(1)!.isEmpty ? '0' : m.group(1)!).split(';').map((s) => int.tryParse(s) ?? 0).toList();
    for (var i = 0; i < codes.length; i++) {
      final c = codes[i];
      if (c == 0) {
        fg = null;
        rgb = null;
        bold = dim = underline = false;
      } else if (c == 1) {
        bold = true;
      } else if (c == 2) {
        dim = true;
      } else if (c == 4) {
        underline = true;
      } else if (c == 22) {
        bold = dim = false;
      } else if (c == 24) {
        underline = false;
      } else if (c >= 30 && c <= 37) {
        fg = c - 30;
        rgb = null;
      } else if (c >= 90 && c <= 97) {
        fg = c - 90 + 8;
        rgb = null;
      } else if (c == 39) {
        fg = null;
        rgb = null;
      } else if (c == 38 && i + 2 < codes.length && codes[i + 1] == 5) {
        final n = codes[i + 2].clamp(0, 255);
        fg = n < 16 ? n : null;
        rgb = n >= 16 ? _xterm256(n) : null;
        i += 2;
      } else if (c == 38 && i + 4 < codes.length && codes[i + 1] == 2) {
        fg = null;
        rgb = 0xFF000000 | (codes[i + 2].clamp(0, 255) << 16) | (codes[i + 3].clamp(0, 255) << 8) | codes[i + 4].clamp(0, 255);
        i += 4;
      } else if ((c == 48 || c == 58) && i + 2 < codes.length && codes[i + 1] == 5) {
        // 跳过背景/下划线 256 色扩展参数，避免参数字节被误解析为前景色或样式码。
        i += 2;
      } else if ((c == 48 || c == 58) && i + 4 < codes.length && codes[i + 1] == 2) {
        // 跳过背景/下划线 24-bit 真彩色扩展参数。
        i += 4;
      }
    }
  }
  emit(text.substring(pos));
  return out;
}

int _xterm256(int raw) {
  final n = raw.clamp(16, 255);
  if (n >= 232) {
    final v = 8 + (n - 232) * 10;
    return 0xFF000000 | (v << 16) | (v << 8) | v;
  }
  final i = n - 16;
  int c(int x) => x == 0 ? 0 : 55 + x * 40;
  return 0xFF000000 | (c(i ~/ 36) << 16) | (c((i ~/ 6) % 6) << 8) | c(i % 6);
}

/// 去掉控制序列后的纯文本（复制、搜索、摘要用）。
String stripAnsi(String input) => parseAnsi(input).map((s) => s.text).join();

// ---------------------------------------------------------------------------
// 步骤的动作：命令、读写文件、搜索、MCP 工具……
// ---------------------------------------------------------------------------

enum ActionKind { execute, read, edit, search, fetch, delete, move, think, mcp, other }

extension ActionKindLabel on ActionKind {
  String get label => switch (this) {
        ActionKind.execute => '命令',
        ActionKind.read => '读取',
        ActionKind.edit => '修改',
        ActionKind.search => '搜索',
        ActionKind.fetch => '获取',
        ActionKind.delete => '删除',
        ActionKind.move => '移动',
        ActionKind.think => '思考',
        ActionKind.mcp => '圆桌工具',
        ActionKind.other => '工具',
      };
}

/// 工具步骤里能读出的结构化信息。
@immutable
class StepAction {
  const StepAction({
    required this.kind,
    this.command,
    this.cwd,
    this.exitCode,
    this.durationMs,
    this.paths = const [],
    this.server,
    this.tool,
  });

  final ActionKind kind;
  final String? command;
  final String? cwd;
  final int? exitCode;
  final int? durationMs;
  final List<String> paths;
  final String? server;
  final String? tool;

  bool get isCommand => kind == ActionKind.execute && (command?.isNotEmpty ?? false);
  bool get failed => exitCode != null && exitCode != 0;
}

ActionKind _kindOf(String? toolKind, String? nativeType, Json a) {
  if (nativeType == 'mcpToolCall' || (a['server'] is String && a['tool'] is String)) return ActionKind.mcp;
  return switch (toolKind) {
    'execute' => ActionKind.execute,
    'read' => ActionKind.read,
    'edit' => ActionKind.edit,
    'search' => ActionKind.search,
    'fetch' => ActionKind.fetch,
    'delete' => ActionKind.delete,
    'move' => ActionKind.move,
    'think' => ActionKind.think,
    _ => a['command'] is String ? ActionKind.execute : ActionKind.other,
  };
}

/// 工具步骤的动作；不是工具的步骤返回 null。
StepAction? actionOf(ProcessStep s) {
  if (s.group != 'tools' && s.kind != 'tool') return null;
  final a = s.attributes;
  final kind = _kindOf(a['toolKind'] as String?, a['nativeType'] as String?, a);
  final paths = <String>{
    if (a['path'] is String && (a['path'] as String).isNotEmpty) a['path'] as String,
    if (a['locations'] is String)
      for (final p in (a['locations'] as String).split('\n'))
        if (p.trim().isNotEmpty) p.trim(),
    if (a['paths'] is List)
      for (final p in a['paths'] as List)
        if (p is String && p.isNotEmpty) p,
  }.toList();
  final command = a['command'] is String ? a['command'] as String : (kind == ActionKind.execute ? s.title : null);
  return StepAction(
    kind: kind,
    command: command,
    cwd: a['cwd'] as String?,
    exitCode: (a['exitCode'] as num?)?.toInt(),
    durationMs: s.durationMs ?? (a['durationMs'] as num?)?.toInt(),
    paths: paths,
    server: a['server'] as String?,
    tool: (a['tool'] ?? a['toolName']) as String?,
  );
}

// ---------------------------------------------------------------------------
// 用量
// ---------------------------------------------------------------------------

/// 一个回合的用量：token（Codex）、上下文占用（Agy）、缓存读写、最终答复字数。
/// Codex 的 output 已包含 reasoning，不得重复相加；字段缺失保持 null（不渲染为 0）。
@immutable
class TurnUsage {
  const TurnUsage({
    this.input,
    this.cached,
    this.cachedRead,
    this.cachedWrite,
    this.output,
    this.reasoning,
    this.total,
    this.contextUsed,
    this.contextSize,
    this.responseChars,
  });

  final int? input;
  final int? cached;
  final int? cachedRead;
  final int? cachedWrite;
  final int? output;
  final int? reasoning;
  final int? total;
  final int? contextUsed;
  final int? contextSize;
  final int? responseChars;

  /// 合计 token：优先宿主给的 total，否则输入 + 输出（output 已含 reasoning）。
  int? get tokens => total ?? ((input == null && output == null) ? null : (input ?? 0) + (output ?? 0));
  double? get contextRatio =>
      contextUsed == null || contextSize == null || contextSize == 0 ? null : contextUsed! / contextSize!;
  bool get isEmpty =>
      tokens == null &&
      contextRatio == null &&
      responseChars == null &&
      cached == null &&
      cachedRead == null &&
      cachedWrite == null;

  factory TurnUsage.fromSummary(Json a) {
    int? n(String k) => (a[k] as num?)?.toInt();
    final input = n('inputTokens');
    final cachedInput = n('cachedInputTokens');
    final cachedRead = n('cachedReadTokens');
    final cachedWrite = n('cachedWriteTokens');
    final output = n('outputTokens');
    final reasoning = n('reasoningOutputTokens');
    final total = n('totalTokens');
    final used = n('used');
    final size = n('size') ?? n('modelContextWindow');
    final chars = n('characters');
    return TurnUsage(
      input: input,
      cached: cachedInput ?? cachedRead,
      cachedRead: cachedRead,
      cachedWrite: cachedWrite,
      output: output,
      reasoning: reasoning,
      total: total,
      contextUsed: used ?? (size != null ? input : null),
      contextSize: size,
      responseChars: chars,
    );
  }
}

TurnUsage usageOf(Iterable<ProcessStep> steps) {
  int? input, cached, cachedRead, cachedWrite, output, reasoning, total, used, size, chars;
  for (final s in steps) {
    if (s.group != 'usage') continue;
    final a = s.attributes;
    int? n(String k) => (a[k] as num?)?.toInt();
    switch (s.kind) {
      case 'tokens':
        input = n('inputTokens') ?? input;
        cached = n('cachedInputTokens') ?? cached;
        cachedRead = n('cachedReadTokens') ?? cachedRead;
        cachedWrite = n('cachedWriteTokens') ?? cachedWrite;
        output = n('outputTokens') ?? output;
        reasoning = n('reasoningOutputTokens') ?? reasoning;
        total = n('totalTokens') ?? total;
        size = n('modelContextWindow') ?? size;
      case 'context':
        used = n('used') ?? used;
        size = n('size') ?? size;
        cachedRead = n('cachedReadTokens') ?? cachedRead;
        cachedWrite = n('cachedWriteTokens') ?? cachedWrite;
      case 'response':
        chars = n('characters') ?? chars;
    }
  }
  return TurnUsage(
    input: input,
    cached: cached ?? cachedRead,
    cachedRead: cachedRead,
    cachedWrite: cachedWrite,
    output: output,
    reasoning: reasoning,
    total: total,
    contextUsed: used ?? (size != null ? input : null),
    contextSize: size,
    responseChars: chars,
  );
}

// ---------------------------------------------------------------------------
// 文件：本回合读过、改过、新建、删除的文件
// ---------------------------------------------------------------------------

enum FileOp { read, edit, create, delete, rename }

extension FileOpLabel on FileOp {
  String get label => switch (this) {
        FileOp.read => '读取',
        FileOp.edit => '修改',
        FileOp.create => '新建',
        FileOp.delete => '删除',
        FileOp.rename => '重命名',
      };
}

/// 一个文件在本回合里的经历。
class FileTouch {
  FileTouch(this.path);
  final String path;
  String? oldPath;
  final ops = <FileOp>{};
  int additions = 0;
  int deletions = 0;
  final patches = <String>[];
  final stepIds = <String>[];

  String get name => path.split(RegExp(r'[\\/]')).last;
  String get dir {
    final i = path.lastIndexOf(RegExp(r'[\\/]'));
    return i <= 0 ? '' : path.substring(0, i);
  }

  bool get changed => ops.any((o) => o != FileOp.read);
}

String _normPath(String p) => p.trim().replaceAll(r'\', '/');

/// 汇总文件：变更（结构化清单优先，否则解析 diff 文本）、修改类工具的路径、读取类工具的路径。
/// [textOf] 返回已读取的步骤正文（未读取时为 null，此时只能用属性里的路径）。
List<FileTouch> filesOf(Iterable<ProcessStep> steps, String? Function(String stepId) textOf) {
  final map = <String, FileTouch>{};
  final toolEdits = <(String, List<DiffFile>)>[];
  FileTouch at(String path) => map.putIfAbsent(_normPath(path), () => FileTouch(_normPath(path)));

  for (final s in steps) {
    if (s.group == 'changes') {
      final structured = s.attributes['files'];
      final List<DiffFile> files;
      if (structured is List) {
        files = [for (final f in structured) if (f is Map) DiffFile.fromJson(f.cast<String, Object?>())];
      } else {
        final text = textOf(s.id);
        files = text == null ? const [] : parseDiffFiles(text);
      }
      for (final f in files) {
        if (f.path.isEmpty) continue;
        final t = at(f.path)
          ..additions += f.additions
          ..deletions += f.deletions
          ..stepIds.add(s.id);
        if (f.oldPath != null && f.oldPath!.isNotEmpty) t.oldPath = f.oldPath;
        t.ops.add(switch (f.kind) {
          FileChangeKind.add => FileOp.create,
          FileChangeKind.delete => FileOp.delete,
          FileChangeKind.rename => FileOp.rename,
          FileChangeKind.modify => FileOp.edit,
        });
        if (f.patch.isNotEmpty) t.patches.add(f.patch);
      }
      continue;
    }
    final a = actionOf(s);
    if (a == null) continue;
    final op = switch (a.kind) {
      ActionKind.read || ActionKind.search => FileOp.read,
      ActionKind.edit => FileOp.edit,
      ActionKind.delete => FileOp.delete,
      ActionKind.move => FileOp.rename,
      _ => null,
    };
    if (op == null) continue;
    for (final p in a.paths) {
      at(p)
        ..ops.add(op)
        ..stepIds.add(s.id);
    }
    // Codex 的修改文件工具没有路径属性，正文是“路径 + diff”：拆出来，留到变更分组之后再合并。
    if (a.kind == ActionKind.edit && a.paths.isEmpty) {
      final text = textOf(s.id);
      if (text != null) toolEdits.add((s.id, parseDiffFiles(text)));
    }
  }
  // 变更分组没覆盖到的文件才计入工具里的增删行，避免同一处改动算两遍。
  for (final (stepId, files) in toolEdits) {
    for (final f in files) {
      if (f.path.isEmpty) continue;
      final known = map.containsKey(_normPath(f.path)) && map[_normPath(f.path)]!.patches.isNotEmpty;
      final t = at(f.path)
        ..ops.add(switch (f.kind) {
          FileChangeKind.add => FileOp.create,
          FileChangeKind.delete => FileOp.delete,
          FileChangeKind.rename => FileOp.rename,
          FileChangeKind.modify => FileOp.edit,
        })
        ..stepIds.add(stepId);
      if (!known) {
        t
          ..additions += f.additions
          ..deletions += f.deletions;
        if (f.patch.isNotEmpty) t.patches.add(f.patch);
      }
    }
  }
  final list = map.values.toList()
    ..sort((x, y) {
      final cx = x.changed ? 0 : 1, cy = y.changed ? 0 : 1;
      return cx != cy ? cx - cy : x.path.compareTo(y.path);
    });
  return list;
}
