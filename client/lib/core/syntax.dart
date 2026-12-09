/// 轻量的多语言语法高亮：按扩展名选语言，逐行扫描并在行之间保留块注释 / 多行字符串状态，
/// 文件预览、消息里的代码块和差异视图共用。不追求完整语法，只把注释、字符串、关键字、
/// 数字、类型、函数调用、常量、装饰器、属性名和标记标签区分开。
library;

import 'package:material_ui/material_ui.dart';

import 'theme.dart';

enum Tok { plain, comment, string, keyword, number, type, function, constant, decorator, property, tag, attribute, heading, inserted, deleted, meta }

@immutable
class SyntaxSpec {
  const SyntaxSpec({
    required this.id,
    this.keywords = const {},
    this.constants = const {},
    this.types = const {},
    this.lineComments = const [],
    this.blockComment,
    this.quotes = const ['"', "'"],
    this.multiline = const [],
    this.decorators = false,
    this.caseInsensitive = false,
    this.dollarVars = false,
    this.keyValue = false,
    this.markup = false,
    this.markdown = false,
    this.diff = false,
  });

  final String id;
  final Set<String> keywords;
  final Set<String> constants;
  final Set<String> types;
  final List<String> lineComments;
  final (String, String)? blockComment;
  final List<String> quotes;

  /// 跨行字符串的定界符（Python 的三引号、JS 的反引号）。
  final List<String> multiline;
  final bool decorators;
  final bool caseInsensitive;
  final bool dollarVars;

  /// JSON / YAML / TOML / INI：行首（或缩进、短横线之后）的 `key:` / `key =` 着色为属性名。
  final bool keyValue;
  final bool markup;
  final bool markdown;
  final bool diff;
}

const _cLike = {
  'if', 'else', 'for', 'while', 'do', 'switch', 'case', 'default', 'break', 'continue', 'return', 'goto', 'try', 'catch',
  'finally', 'throw', 'new', 'delete', 'class', 'struct', 'enum', 'interface', 'extends', 'implements', 'public', 'private',
  'protected', 'static', 'const', 'final', 'virtual', 'override', 'abstract', 'import', 'package', 'namespace', 'using',
  'typedef', 'sizeof', 'void', 'this', 'super', 'in', 'is', 'as', 'with', 'async', 'await', 'yield', 'var', 'let',
};

final Map<String, SyntaxSpec> _specs = {
  'python': const SyntaxSpec(
    id: 'python',
    keywords: {
      'def', 'class', 'return', 'if', 'elif', 'else', 'for', 'while', 'break', 'continue', 'pass', 'import', 'from', 'as',
      'try', 'except', 'finally', 'raise', 'with', 'lambda', 'yield', 'async', 'await', 'and', 'or', 'not', 'in', 'is',
      'global', 'nonlocal', 'del', 'assert', 'match', 'case', 'self', 'cls',
    },
    constants: {'None', 'True', 'False', 'NotImplemented', 'Ellipsis', '__name__', '__file__'},
    types: {'int', 'str', 'float', 'bool', 'bytes', 'list', 'dict', 'set', 'tuple', 'object', 'type'},
    lineComments: ['#'],
    quotes: ['"', "'"],
    multiline: ['"""', "'''"],
    decorators: true,
  ),
  'dart': const SyntaxSpec(
    id: 'dart',
    keywords: {
      ..._cLike, 'late', 'required', 'factory', 'get', 'set', 'operator', 'mixin', 'on', 'show', 'hide', 'library', 'part',
      'of', 'export', 'external', 'covariant', 'dynamic', 'sealed', 'base', 'when', 'rethrow', 'assert', 'deferred',
    },
    constants: {'true', 'false', 'null'},
    types: {'int', 'double', 'num', 'bool', 'String', 'List', 'Map', 'Set', 'Future', 'Stream', 'Object', 'Never', 'Iterable'},
    lineComments: ['//'],
    blockComment: ('/*', '*/'),
    multiline: ['"""', "'''"],
    decorators: true,
    dollarVars: true,
  ),
  'js': const SyntaxSpec(
    id: 'js',
    keywords: {
      ..._cLike, 'function', 'typeof', 'instanceof', 'of', 'export', 'from', 'constructor', 'get', 'set',
      'type', 'readonly', 'declare', 'module', 'keyof', 'infer', 'satisfies',
    },
    constants: {'true', 'false', 'null', 'undefined', 'NaN', 'Infinity'},
    types: {'string', 'number', 'boolean', 'any', 'unknown', 'never', 'object', 'Promise', 'Array', 'Record'},
    lineComments: ['//'],
    blockComment: ('/*', '*/'),
    quotes: ['"', "'"],
    multiline: ['`'],
    decorators: true,
  ),
  'c': const SyntaxSpec(
    id: 'c',
    keywords: {
      ..._cLike, 'fn', 'mut', 'impl', 'trait', 'pub', 'use', 'mod', 'crate', 'match', 'loop', 'where', 'func', 'go',
      'defer', 'chan', 'select', 'range', 'map', 'type', 'unsafe', 'extern', 'inline', 'template', 'typename', 'auto',
      'register', 'volatile', 'signed', 'unsigned', 'long', 'short', 'char', 'int', 'float', 'double', 'bool', 'string',
      'readonly', 'internal', 'sealed', 'out', 'ref', 'params', 'event', 'delegate', 'lock', 'foreach', 'def',
    },
    constants: {'true', 'false', 'null', 'nullptr', 'nil', 'NULL', 'None', 'Some', 'Ok', 'Err', 'iota'},
    lineComments: ['//'],
    blockComment: ('/*', '*/'),
    quotes: ['"', "'"],
    multiline: ['`'],
    decorators: true,
  ),
  'shell': const SyntaxSpec(
    id: 'shell',
    keywords: {
      'if', 'then', 'else', 'elif', 'fi', 'for', 'while', 'until', 'do', 'done', 'case', 'esac', 'in', 'function', 'return',
      'export', 'local', 'readonly', 'source', 'set', 'unset', 'shift', 'exit', 'echo', 'cd', 'sudo',
    },
    constants: {'true', 'false'},
    lineComments: ['#'],
    dollarVars: true,
  ),
  'powershell': const SyntaxSpec(
    id: 'powershell',
    keywords: {
      'if', 'else', 'elseif', 'foreach', 'for', 'while', 'do', 'until', 'switch', 'function', 'param', 'return', 'try',
      'catch', 'finally', 'throw', 'begin', 'process', 'end', 'break', 'continue', 'in', 'exit', 'filter',
    },
    constants: {r'$true', r'$false', r'$null'},
    lineComments: ['#'],
    blockComment: ('<#', '#>'),
    dollarVars: true,
    caseInsensitive: true,
  ),
  'sql': const SyntaxSpec(
    id: 'sql',
    keywords: {
      'select', 'from', 'where', 'insert', 'into', 'values', 'update', 'set', 'delete', 'create', 'table', 'index', 'view',
      'drop', 'alter', 'add', 'column', 'primary', 'key', 'foreign', 'references', 'join', 'left', 'right', 'inner', 'outer',
      'on', 'group', 'by', 'order', 'having', 'limit', 'offset', 'and', 'or', 'not', 'in', 'is', 'like', 'as', 'distinct',
      'union', 'all', 'exists', 'case', 'when', 'then', 'else', 'end', 'default', 'unique', 'if', 'begin', 'commit',
      'rollback', 'transaction', 'with', 'returning', 'asc', 'desc', 'integer', 'text', 'real', 'blob', 'varchar',
    },
    constants: {'null', 'true', 'false'},
    lineComments: ['--'],
    blockComment: ('/*', '*/'),
    caseInsensitive: true,
  ),
  'json': const SyntaxSpec(id: 'json', constants: {'true', 'false', 'null'}, quotes: ['"'], keyValue: true),
  'yaml': const SyntaxSpec(
    id: 'yaml',
    constants: {'true', 'false', 'null', 'yes', 'no', 'on', 'off', '~'},
    lineComments: ['#'],
    keyValue: true,
  ),
  'toml': const SyntaxSpec(
    id: 'toml',
    constants: {'true', 'false'},
    lineComments: ['#', ';'],
    multiline: ['"""', "'''"],
    keyValue: true,
  ),
  'css': const SyntaxSpec(
    id: 'css',
    keywords: {'important', 'media', 'import', 'keyframes', 'supports', 'font-face', 'from', 'to'},
    lineComments: ['//'],
    blockComment: ('/*', '*/'),
    keyValue: true,
  ),
  'markup': const SyntaxSpec(id: 'markup', blockComment: ('<!--', '-->'), markup: true),
  'markdown': const SyntaxSpec(id: 'markdown', markdown: true, quotes: []),
  'diff': const SyntaxSpec(id: 'diff', diff: true, quotes: []),
  'generic': const SyntaxSpec(
    id: 'generic',
    keywords: {
      'def', 'async', 'await', 'return', 'if', 'elif', 'else', 'is', 'not', 'and', 'or', 'import', 'from', 'class', 'for',
      'in', 'while', 'try', 'except', 'raise', 'with', 'as', 'lambda', 'yield', 'pass', 'self', 'const', 'final', 'var',
      'let', 'function', 'new', 'catch', 'throw', 'switch', 'case', 'break', 'continue',
    },
    constants: {'None', 'True', 'False', 'null', 'true', 'false', 'undefined'},
    lineComments: ['#', '//'],
    blockComment: ('/*', '*/'),
    decorators: true,
  ),
};

/// 语言别名与扩展名（消息代码块的 ```lang 也走这里）。
const _aliases = <String, String>{
  'py': 'python', 'pyw': 'python', 'pyi': 'python', 'python': 'python', 'ipynb': 'json',
  'dart': 'dart',
  'js': 'js', 'jsx': 'js', 'mjs': 'js', 'cjs': 'js', 'ts': 'js', 'tsx': 'js', 'javascript': 'js', 'typescript': 'js',
  'vue': 'markup', 'svelte': 'markup',
  'c': 'c', 'h': 'c', 'cc': 'c', 'cpp': 'c', 'cxx': 'c', 'hpp': 'c', 'hxx': 'c', 'cs': 'c', 'csharp': 'c', 'java': 'c',
  'kt': 'c', 'kts': 'c', 'kotlin': 'c', 'go': 'c', 'golang': 'c', 'rs': 'c', 'rust': 'c', 'swift': 'c', 'scala': 'c',
  'php': 'c', 'cu': 'c', 'gradle': 'c', 'groovy': 'c', 'm': 'c', 'mm': 'c',
  'sh': 'shell', 'bash': 'shell', 'zsh': 'shell', 'shell': 'shell', 'console': 'shell', 'fish': 'shell', 'env': 'shell',
  'bat': 'shell', 'cmd': 'shell', 'makefile': 'shell', 'mk': 'shell', 'dockerfile': 'shell', 'cmake': 'shell',
  'ps1': 'powershell', 'psm1': 'powershell', 'psd1': 'powershell', 'powershell': 'powershell', 'pwsh': 'powershell',
  'sql': 'sql', 'sqlite': 'sql', 'psql': 'sql',
  'json': 'json', 'jsonl': 'json', 'ndjson': 'json', 'json5': 'json', 'jsonc': 'json', 'geojson': 'json', 'arb': 'json',
  'yaml': 'yaml', 'yml': 'yaml',
  'toml': 'toml', 'ini': 'toml', 'cfg': 'toml', 'conf': 'toml', 'properties': 'toml', 'lock': 'toml', 'editorconfig': 'toml',
  'css': 'css', 'scss': 'css', 'sass': 'css', 'less': 'css',
  'html': 'markup', 'htm': 'markup', 'xml': 'markup', 'svg': 'markup', 'xaml': 'markup', 'plist': 'markup', 'csproj': 'markup',
  'md': 'markdown', 'markdown': 'markdown', 'mdx': 'markdown',
  'diff': 'diff', 'patch': 'diff',
  'rb': 'python', 'ruby': 'python', 'r': 'python', 'jl': 'python', 'lua': 'sql', 'pl': 'shell',
};

/// 按文件名（或代码块语言名）选语言；不认识时返回 null（按纯文本显示）。
SyntaxSpec? syntaxFor(String nameOrLanguage) {
  final raw = nameOrLanguage.trim().toLowerCase();
  if (raw.isEmpty) return null;
  final base = raw.split(RegExp(r'[\\/]')).last;
  if (base == 'dockerfile' || base == 'makefile' || base.startsWith('dockerfile.')) return _specs['shell'];
  if (base == '.gitignore' || base == '.dockerignore' || base == '.env' || base.startsWith('.env.')) return _specs['shell'];
  final dot = base.lastIndexOf('.');
  final key = dot >= 0 ? base.substring(dot + 1) : base;
  final id = _aliases[key];
  return id == null ? null : _specs[id];
}

/// 不知道语言时的通用规则（与旧版代码块高亮一致）。
SyntaxSpec get genericSyntax => _specs['generic']!;

@immutable
class TokSpan {
  const TokSpan(this.start, this.end, this.kind);
  final int start;
  final int end;
  final Tok kind;
}

/// 逐行高亮器：保留跨行的块注释 / 多行字符串状态。
class LineHighlighter {
  LineHighlighter(this.spec);
  final SyntaxSpec spec;

  /// 正在等待的结束定界符（块注释或多行字符串）。
  String? _open;
  Tok _openKind = Tok.plain;
  bool _inFence = false;

  static final _ident = RegExp(r'[A-Za-z_$][\w$]*');
  static final _cssIdent = RegExp(r'[A-Za-z_\-][\w\-]*');
  static final _number = RegExp(r'(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d+)?)[a-zA-Z%]*');

  List<TokSpan> line(String s) {
    if (spec.diff) return _diffLine(s);
    if (spec.markdown) return _markdownLine(s);
    final out = <TokSpan>[];
    var i = 0;
    final n = s.length;
    void add(int a, int b, Tok k) {
      if (b > a) out.add(TokSpan(a, b, k));
    }

    if (_open != null) {
      final end = _closing(s, 0, _open!);
      if (end < 0) {
        add(0, n, _openKind);
        return out;
      }
      add(0, end, _openKind);
      i = end;
      _open = null;
    }
    if (spec.keyValue) {
      final kv = RegExp(r'^(\s*(?:-\s+)?)("[^"]*"|[A-Za-z0-9_.\-\[\]]+)(\s*)([:=])').firstMatch(s.substring(i));
      if (kv != null && !(spec.id == 'yaml' && kv.group(2)!.startsWith('-'))) {
        final keyStart = i + kv.group(1)!.length;
        final keyEnd = keyStart + kv.group(2)!.length;
        add(keyStart, keyEnd, kv.group(2)!.startsWith('[') ? Tok.type : Tok.property);
        i = keyEnd;
      } else if (spec.id == 'toml' && RegExp(r'^\s*\[').hasMatch(s)) {
        add(0, n, Tok.type);
        return out;
      }
    }
    while (i < n) {
      final ch = s[i];
      if (ch == ' ' || ch == '\t') {
        i++;
        continue;
      }
      // 行注释
      var matched = false;
      for (final lc in spec.lineComments) {
        if (s.startsWith(lc, i) && !(lc == '#' && spec.id == 'css')) {
          if (lc == '#' && spec.dollarVars && i > 0 && s[i - 1] == r'$') continue;
          add(i, n, Tok.comment);
          return out;
        }
      }
      // 块注释
      final block = spec.blockComment;
      if (block != null && s.startsWith(block.$1, i)) {
        final end = _closing(s, i + block.$1.length, block.$2);
        if (end < 0) {
          add(i, n, Tok.comment);
          _open = block.$2;
          _openKind = Tok.comment;
          return out;
        }
        add(i, end, Tok.comment);
        i = end;
        continue;
      }
      // 多行字符串
      for (final m in spec.multiline) {
        if (s.startsWith(m, i)) {
          final end = _closing(s, i + m.length, m, escapes: m == '`');
          if (end < 0) {
            add(i, n, Tok.string);
            _open = m;
            _openKind = Tok.string;
            return out;
          }
          add(i, end, Tok.string);
          i = end;
          matched = true;
          break;
        }
      }
      if (matched) continue;
      if (spec.markup && ch == '<') {
        final m = RegExp(r'</?([A-Za-z][\w:.\-]*)').matchAsPrefix(s, i);
        if (m != null) {
          add(i, m.end, Tok.tag);
          i = m.end;
          // 属性 name="value"
          while (i < n && s[i] != '>') {
            final attr = RegExp(r'\s*([A-Za-z_:][\w:.\-]*)').matchAsPrefix(s, i);
            if (attr != null && attr.end > i) {
              add(attr.start + attr.group(0)!.indexOf(attr.group(1)!), attr.end, Tok.attribute);
              i = attr.end;
              continue;
            }
            final q = s[i];
            if (q == '"' || q == "'") {
              final end = _closing(s, i + 1, q, escapes: false);
              final stop = end < 0 ? n : end;
              add(i, stop, Tok.string);
              i = stop;
              continue;
            }
            i++;
          }
          if (i < n && s[i] == '>') i++;
          continue;
        }
      }
      // 字符串
      if (spec.quotes.contains(ch)) {
        final end = _closing(s, i + 1, ch, escapes: true);
        final stop = end < 0 ? n : end;
        final isKey = spec.keyValue && RegExp(r'^\s*:').hasMatch(s.substring(stop));
        add(i, stop, isKey ? Tok.property : Tok.string);
        i = stop;
        continue;
      }
      // 数字
      if (RegExp(r'[0-9]').hasMatch(ch) || (ch == '.' && i + 1 < n && RegExp(r'[0-9]').hasMatch(s[i + 1]))) {
        if (i == 0 || !RegExp(r'[\w$]').hasMatch(s[i - 1])) {
          final m = _number.matchAsPrefix(s, i);
          if (m != null && m.end > i) {
            add(i, m.end, Tok.number);
            i = m.end;
            continue;
          }
        }
      }
      // 装饰器 / 注解
      if (ch == '@' && spec.decorators) {
        final m = _ident.matchAsPrefix(s, i + 1);
        if (m != null) {
          add(i, m.end, Tok.decorator);
          i = m.end;
          continue;
        }
      }
      // $变量
      if (ch == r'$' && spec.dollarVars) {
        final m = RegExp(r'\$(?:\{[^}]*\}|[A-Za-z_][\w:]*|[0-9@#?*!$-])').matchAsPrefix(s, i);
        if (m != null) {
          final word = m.group(0)!;
          add(i, m.end, spec.constants.contains(word.toLowerCase()) ? Tok.constant : Tok.constant);
          i = m.end;
          continue;
        }
      }
      if (spec.id == 'css' && ch == '#') {
        final m = RegExp(r'#[0-9a-fA-F]{3,8}\b').matchAsPrefix(s, i);
        if (m != null) {
          add(i, m.end, Tok.number);
          i = m.end;
          continue;
        }
      }
      final m = (spec.id == 'css' || spec.id == 'powershell' ? _cssIdent : _ident).matchAsPrefix(s, i);
      if (m != null && m.end > i) {
        final word = m.group(0)!;
        final probe = spec.caseInsensitive ? word.toLowerCase() : word;
        Tok kind;
        if (spec.keywords.contains(probe)) {
          kind = Tok.keyword;
        } else if (spec.constants.contains(probe)) {
          kind = Tok.constant;
        } else if (spec.types.contains(word)) {
          kind = Tok.type;
        } else if (_nextNonSpace(s, m.end) == '(') {
          kind = Tok.function;
        } else if (spec.id == 'powershell' && RegExp(r'^[A-Z][a-z]+-[A-Z]').hasMatch(word)) {
          kind = Tok.function;
        } else if (word.length > 1 &&
            RegExp(r'^[A-Z]').hasMatch(word) &&
            RegExp(r'[a-z]').hasMatch(word) &&
            spec.id != 'sql' &&
            spec.id != 'shell') {
          kind = Tok.type;
        } else if (word.length > 1 && RegExp(r'^[A-Z][A-Z0-9_]+$').hasMatch(word) && spec.id != 'sql') {
          kind = Tok.constant;
        } else {
          kind = Tok.plain;
        }
        add(i, m.end, kind);
        i = m.end;
        continue;
      }
      i++;
    }
    return out;
  }

  /// 从 [from] 起找结束定界符 [close]，返回它之后的位置；没有返回 -1。
  static int _closing(String s, int from, String close, {bool escapes = true}) {
    var i = from;
    while (i < s.length) {
      if (escapes && s[i] == r'\') {
        i += 2;
        continue;
      }
      if (s.startsWith(close, i)) return i + close.length;
      i++;
    }
    return -1;
  }

  static String? _nextNonSpace(String s, int from) {
    for (var i = from; i < s.length; i++) {
      if (s[i] != ' ' && s[i] != '\t') return s[i];
    }
    return null;
  }

  List<TokSpan> _diffLine(String s) {
    if (s.isEmpty) return const [];
    if (s.startsWith('+++') || s.startsWith('---') || s.startsWith('diff ') || s.startsWith('index ')) {
      return [TokSpan(0, s.length, Tok.meta)];
    }
    if (s.startsWith('@@')) return [TokSpan(0, s.length, Tok.keyword)];
    if (s.startsWith('+')) return [TokSpan(0, s.length, Tok.inserted)];
    if (s.startsWith('-')) return [TokSpan(0, s.length, Tok.deleted)];
    return const [];
  }

  List<TokSpan> _markdownLine(String s) {
    if (s.trimLeft().startsWith('```') || s.trimLeft().startsWith('~~~')) {
      _inFence = !_inFence;
      return [TokSpan(0, s.length, Tok.meta)];
    }
    if (_inFence) return [TokSpan(0, s.length, Tok.string)];
    final out = <TokSpan>[];
    final h = RegExp(r'^\s{0,3}#{1,6}\s').firstMatch(s);
    if (h != null) return [TokSpan(0, s.length, Tok.heading)];
    final list = RegExp(r'^\s*(?:[-*+]|\d+[.)])\s').firstMatch(s);
    if (list != null) out.add(TokSpan(list.start, list.end, Tok.keyword));
    if (s.startsWith('>')) out.add(const TokSpan(0, 1, Tok.comment));
    for (final m in RegExp(r'`[^`]+`|\*\*[^*]+\*\*|\[[^\]]*\]\([^)]*\)').allMatches(s)) {
      final t = m.group(0)!;
      out.add(TokSpan(m.start, m.end, t.startsWith('`') ? Tok.string : (t.startsWith('[') ? Tok.function : Tok.constant)));
    }
    out.sort((a, b) => a.start.compareTo(b.start));
    return out;
  }
}

/// 主题配色。
@immutable
class SyntaxPalette {
  const SyntaxPalette(this.c);
  final AppColors c;

  TextStyle? style(Tok kind) {
    final dark = c.isDark;
    return switch (kind) {
      Tok.plain => null,
      Tok.comment => TextStyle(color: c.textTertiary, fontStyle: FontStyle.italic),
      Tok.string => TextStyle(color: dark ? const Color(0xFF8FE3B0) : const Color(0xFF0A7F4F)),
      Tok.keyword => TextStyle(color: dark ? const Color(0xFFC9A7FF) : const Color(0xFF7C3AED), fontWeight: FontWeight.w500),
      Tok.number => TextStyle(color: dark ? const Color(0xFFFFC27A) : const Color(0xFFB45309)),
      Tok.type => TextStyle(color: dark ? const Color(0xFF7FDBCA) : const Color(0xFF0F766E)),
      Tok.function => TextStyle(color: dark ? const Color(0xFF82AAFF) : const Color(0xFF1D4ED8)),
      Tok.constant => TextStyle(color: dark ? const Color(0xFFF78C6C) : const Color(0xFFC2410C)),
      Tok.decorator => TextStyle(color: dark ? const Color(0xFFFFCB6B) : const Color(0xFFA16207)),
      Tok.property => TextStyle(color: dark ? const Color(0xFF9CDCFE) : const Color(0xFF0369A1)),
      Tok.tag => TextStyle(color: dark ? const Color(0xFFFF7A90) : const Color(0xFFBE123C)),
      Tok.attribute => TextStyle(color: dark ? const Color(0xFFFFCB6B) : const Color(0xFFA16207)),
      Tok.heading => TextStyle(color: c.accent, fontWeight: FontWeight.w700),
      Tok.inserted => TextStyle(color: c.success),
      Tok.deleted => TextStyle(color: c.danger),
      Tok.meta => TextStyle(color: c.textSecondary, fontWeight: FontWeight.w600),
    };
  }
}

/// 把一行文字和它的记号拼成 TextSpan 列表。
List<TextSpan> spansForLine(String text, List<TokSpan> toks, SyntaxPalette palette) {
  if (toks.isEmpty) return [TextSpan(text: text)];
  final out = <TextSpan>[];
  var at = 0;
  for (final t in toks) {
    final start = t.start.clamp(at, text.length);
    final end = t.end.clamp(start, text.length);
    if (start > at) out.add(TextSpan(text: text.substring(at, start)));
    if (end > start) out.add(TextSpan(text: text.substring(start, end), style: palette.style(t.kind)));
    at = end;
  }
  if (at < text.length) out.add(TextSpan(text: text.substring(at)));
  return out;
}

/// 整段代码高亮（消息代码块、差异视图用）：[language] 是代码块标注的语言或文件名。
List<TextSpan> highlightSource(AppColors c, String code, {String? language}) {
  final spec = (language == null ? null : syntaxFor(language)) ?? genericSyntax;
  final h = LineHighlighter(spec);
  final palette = SyntaxPalette(c);
  final lines = code.split('\n');
  final out = <TextSpan>[];
  for (var i = 0; i < lines.length; i++) {
    out.addAll(spansForLine(lines[i], h.line(lines[i]), palette));
    if (i < lines.length - 1) out.add(const TextSpan(text: '\n'));
  }
  return out;
}
