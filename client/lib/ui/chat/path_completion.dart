import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/file_links.dart';
import '../../core/format.dart';
import '../../core/fuzzy.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/fit_text.dart';
import '../widgets/orbit_loading.dart';

/// 输入框光标前正在输入的路径片段。
///
/// * 含 `/` 或 `\` 的片段（`src/sy`、`./docs/`、`lib\ui\`）按目录逐级补全：[dir] 是已经输完的目录，[partial] 是正在输入的名字；
/// * `@名字` 且没有成员叫这个名字时，在整个项目里模糊搜索文件（[fuzzy] 为 true）。
@immutable
class PathToken {
  const PathToken({
    required this.start,
    required this.end,
    required this.dir,
    required this.partial,
    required this.fuzzy,
    this.separator = '/',
    this.prefix = '',
  });

  /// 片段在全文中的起止（[start] 含 `@` 或 `./` 前缀）。
  final int start;
  final int end;

  /// 项目相对目录（`/` 分隔，根目录为空串）。
  final String dir;
  final String partial;
  final bool fuzzy;

  /// 用户在用的分隔符，补全时沿用。
  final String separator;

  /// 原样保留的前缀（如 `./`）。
  final String prefix;

  String get query => fuzzy ? partial : '$dir\u0000$partial';

  @override
  bool operator ==(Object other) =>
      other is PathToken && other.start == start && other.end == end && other.query == query && other.fuzzy == fuzzy;

  @override
  int get hashCode => Object.hash(start, end, query, fuzzy);
}

final _stop = RegExp(r'''[\s"'`<>()（）【】\[\]{}，。；;：、！？!?|*]''');
final _cjk = RegExp(r'[㐀-鿿豈-﫿]');
final _asciiStart = RegExp(r'[A-Za-z0-9._~]');

/// 找出光标前的路径片段；不像路径时返回 null。[allowFuzzy] 为 false 时 `@名字` 不触发（例如名字匹配到了成员）。
PathToken? pathTokenAt(String text, int cursor, {bool allowFuzzy = true}) {
  if (cursor <= 0 || cursor > text.length) return null;
  if (cursor < text.length && !_stop.hasMatch(text[cursor])) return null; // 光标在单词中间
  var start = cursor;
  while (start > 0 && !_stop.hasMatch(text[start - 1])) {
    start--;
  }
  var token = text.substring(start, cursor);
  if (token.isEmpty || token.length > 240) return null;
  // “修改src/sync”这种中文紧贴路径的写法：去掉前面的中文。
  if (_cjk.hasMatch(token[0]) && (token.contains('/') || token.contains(r'\'))) {
    final first = token.indexOf(_asciiStart);
    final sep = token.indexOf(RegExp(r'[\\/]'));
    if (first > 0 && (sep < 0 || first < sep)) {
      start += first;
      token = token.substring(first);
    }
  }
  final at = token.startsWith('@');
  final body = at ? token.substring(1) : token;
  if (body.contains('://') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(body) || body.startsWith(r'\\')) return null;
  final hasSep = body.contains('/') || body.contains(r'\');
  if (!hasSep) {
    if (!at || !allowFuzzy || body.isEmpty || body.length > 80) return null;
    return PathToken(start: start, end: cursor, dir: '', partial: body, fuzzy: true);
  }
  final separator = body.contains(r'\') && !body.contains('/') ? r'\' : '/';
  var rest = body.replaceAll(r'\', '/');
  var prefix = at ? '@' : '';
  if (rest.startsWith('./')) {
    prefix += body.substring(0, 2);
    rest = rest.substring(2);
  } else if (rest.startsWith('/')) {
    return null; // 绝对路径不在项目内
  }
  if (rest.startsWith('../') || rest.contains('/../') || rest.contains('//')) return null;
  final cut = rest.lastIndexOf('/');
  final dir = cut < 0 ? '' : rest.substring(0, cut);
  final partial = rest.substring(cut + 1);
  if (dir.split('/').any((s) => s == '.' || s == '..')) return null;
  return PathToken(
    start: start,
    end: cursor,
    dir: dir,
    partial: partial,
    fuzzy: false,
    separator: separator,
    prefix: prefix,
  );
}

/// 选中一项后的新文本与光标位置。目录补全后保留分隔符继续往下补；文件补全后补一个空格。
({String text, int cursor}) applyPathCompletion(String text, PathToken token, DirEntry entry) {
  final sep = token.separator;
  String path;
  if (token.fuzzy) {
    path = entry.path.replaceAll('/', sep);
  } else {
    final dirPart = token.dir.isEmpty ? '' : '${token.dir.replaceAll('/', sep)}$sep';
    final keepAt = token.prefix.startsWith('@') ? token.prefix.substring(1) : token.prefix;
    path = '$keepAt$dirPart${entry.name}';
  }
  final after = text.substring(token.end);
  final String insert;
  if (entry.isDirectory) {
    insert = '$path$sep';
  } else {
    insert = after.startsWith(' ') || after.startsWith('\n') ? path : '$path ';
  }
  final next = text.substring(0, token.start) + insert + after;
  return (text: next, cursor: token.start + insert.length);
}

/// 补全候选的加载、缓存、选择状态。
class PathCompletionController extends ChangeNotifier {
  PathToken? _token;
  String? _projectId;
  List<DirEntry> _items = const [];
  int _selected = 0;
  bool _loading = false;
  bool _dismissed = false;
  bool _truncated = false;
  int _seq = 0;
  Timer? _debounce;
  /// 查询结果缓存 20 秒：连续输入、删字回退时不闪烁，成员新写的文件也能很快出现。
  final _cache = <String, (List<DirEntry>, bool, DateTime)>{};

  PathToken? get token => _token;
  List<DirEntry> get items => _items;
  int get selected => _selected;
  bool get loading => _loading;
  bool get truncated => _truncated;
  String? get projectId => _projectId;

  /// 有候选（或正在加载第一批）且没被 Esc 关掉时显示。
  bool get visible => _token != null && !_dismissed && (_items.isNotEmpty || _loading);

  DirEntry? get current => _items.isEmpty ? null : _items[_selected.clamp(0, _items.length - 1)];

  void update(AppController app, String? projectId, PathToken? token) {
    if (token == _token && projectId == _projectId) return;
    final sameQuery = token != null && _token != null && token.query == _token!.query && projectId == _projectId;
    final wasVisible = visible;
    _token = token;
    _projectId = projectId;
    if (!sameQuery) _dismissed = false;
    _debounce?.cancel();
    if (token == null || projectId == null || !app.connected) {
      _seq++;
      _items = const [];
      _loading = false;
      if (wasVisible) notifyListeners();
      return;
    }
    if (sameQuery) {
      if (wasVisible != visible) notifyListeners();
      return;
    }
    final key = '${app.connectionKey}|$projectId|${token.fuzzy}|${token.query}';
    final hit = _cache[key];
    if (hit != null && DateTime.now().difference(hit.$3) > const Duration(seconds: 20)) _cache.remove(key);
    if (hit != null && _cache.containsKey(key)) {
      _seq++;
      _set(hit.$1, hit.$2, token);
      return;
    }
    _loading = true;
    if (!wasVisible) notifyListeners();
    final seq = ++_seq;
    _debounce = Timer(Duration(milliseconds: token.fuzzy ? 160 : 90), () => _fetch(app, projectId, token, key, seq));
  }

  Future<void> _fetch(AppController app, String projectId, PathToken token, String key, int seq) async {
    try {
      List<DirEntry> items;
      var truncated = false;
      if (token.fuzzy) {
        if (app.canSearchFiles) {
          final r = await app.backend.searchProjectFiles(projectId, token.partial, limit: 30);
          items = r.items;
          truncated = r.truncated;
        } else {
          final l = await app.backend.listDirectory(projectId, '', limit: 200, query: token.partial);
          items = l.items;
        }
      } else {
        final l = await app.backend.listDirectory(projectId, token.dir, limit: 200, query: token.partial);
        items = _rank(l.items, token.partial);
        truncated = l.nextOffset != null;
      }
      if (seq != _seq) return;
      _cache[key] = (items, truncated, DateTime.now());
      if (_cache.length > 64) _cache.remove(_cache.keys.first);
      _set(items, truncated, token);
    } on Object {
      if (seq != _seq) return;
      _set(const [], false, token);
    }
  }

  static List<DirEntry> _rank(List<DirEntry> items, String partial) {
    if (partial.isEmpty) return items;
    final scored = <(int, DirEntry)>[];
    for (final e in items) {
      final s = fuzzyPathScore(e.path, e.name, partial.toLowerCase());
      if (s != null) scored.add((s, e));
    }
    scored.sort((a, b) => b.$1.compareTo(a.$1));
    return [for (final s in scored) s.$2];
  }

  void _set(List<DirEntry> items, bool truncated, PathToken token) {
    _items = items.take(40).toList();
    _truncated = truncated;
    _loading = false;
    _selected = 0;
    notifyListeners();
  }

  void move(int delta) {
    if (_items.isEmpty) return;
    _selected = (_selected + delta) % _items.length;
    if (_selected < 0) _selected += _items.length;
    notifyListeners();
  }

  void select(int index) {
    if (index < 0 || index >= _items.length || index == _selected) return;
    _selected = index;
    notifyListeners();
  }

  void dismiss() {
    if (_dismissed) return;
    _dismissed = true;
    notifyListeners();
  }

  /// 项目文件变了（成员写了文件）时清掉缓存。
  void invalidate() => _cache.clear();

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }
}

/// 输入框上方的路径候选列表。
class PathSuggestPanel extends StatefulWidget {
  const PathSuggestPanel({super.key, required this.controller, required this.projectName, required this.onPick});

  final PathCompletionController controller;
  final String projectName;
  final ValueChanged<DirEntry> onPick;

  @override
  State<PathSuggestPanel> createState() => _PathSuggestPanelState();
}

class _PathSuggestPanelState extends State<PathSuggestPanel> {
  static const _rowHeight = 32.0;
  final _scroll = ScrollController();
  int _lastSelected = -1;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _keepVisible(int index, double viewport) {
    if (!_scroll.hasClients || index == _lastSelected) return;
    _lastSelected = index;
    final top = index * _rowHeight;
    final offset = _scroll.offset;
    if (top < offset) {
      _scroll.jumpTo(top);
    } else if (top + _rowHeight > offset + viewport) {
      _scroll.jumpTo(top + _rowHeight - viewport);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ctl = widget.controller;
    final token = ctl.token;
    final items = ctl.items;
    final where = token == null
        ? ''
        : token.fuzzy
            ? '搜索“${token.partial}”'
            : (token.dir.isEmpty ? '根目录' : '${token.dir}/');
    final rows = items.length.clamp(1, 6);
    final height = rows * _rowHeight;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _keepVisible(ctl.selected, height);
    });
    return Container(
      decoration: BoxDecoration(
        color: c.isDark ? Colors.black.withValues(alpha: 0.22) : Colors.white.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.paneBorder),
      ),
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 2, 6, 4),
            child: Row(
              children: [
                Icon(token?.fuzzy == true ? Icons.manage_search_rounded : Icons.folder_open_rounded,
                    size: 14, color: c.textTertiary),
                const SizedBox(width: 6),
                Flexible(
                  child: FitText(
                    '${widget.projectName} · $where',
                    style: TextStyle(fontSize: 11.5, color: c.textSecondary, fontWeight: FontWeight.w500),
                  ),
                ),
                if (ctl.loading) ...[
                  const SizedBox(width: 8),
                  SizedBox(width: 10, height: 10, child: OrbitSpinner(color: c.textTertiary)),
                ],
                const Spacer(),
                if (!isTouchLayout(context))
                  Text('↑↓ 选择 · Tab 补全 · Esc 关闭', style: TextStyle(fontSize: 10.5, color: c.textTertiary)),
              ],
            ),
          ),
          SizedBox(
            height: items.isEmpty ? _rowHeight : height,
            child: items.isEmpty
                ? Center(child: Text('正在查找…', style: TextStyle(fontSize: 12, color: c.textTertiary)))
                : ListView.builder(
                    controller: _scroll,
                    padding: EdgeInsets.zero,
                    itemExtent: _rowHeight,
                    itemCount: items.length,
                    itemBuilder: (context, i) => _Row(
                      entry: items[i],
                      query: token?.partial ?? '',
                      selected: i == ctl.selected,
                      fuzzy: token?.fuzzy ?? false,
                      onHover: () => ctl.select(i),
                      onTap: () => widget.onPick(items[i]),
                    ),
                  ),
          ),
          if (ctl.truncated)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 8, 2),
              child: Text('结果较多，只列出前面的部分；继续输入可以缩小范围',
                  style: TextStyle(fontSize: 10.5, color: c.textTertiary)),
            ),
        ],
      ),
    );
  }
}

bool isTouchLayout(BuildContext context) => MediaQuery.sizeOf(context).width < 720;

class _Row extends StatelessWidget {
  const _Row({
    required this.entry,
    required this.query,
    required this.selected,
    required this.fuzzy,
    required this.onHover,
    required this.onTap,
  });

  final DirEntry entry;
  final String query;
  final bool selected;
  final bool fuzzy;
  final VoidCallback onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final visual = entry.isDirectory ? null : fileVisualOf(entry.name);
    final tint = visual?.color(c.isDark) ?? (c.isDark ? const Color(0xFF7FB4FF) : const Color(0xFF2F6FD6));
    final hits = fuzzyHighlights(entry.name, query);
    final nameStyle = TextStyle(fontSize: 13, color: c.text, fontWeight: FontWeight.w500);
    final meta = entry.isDirectory
        ? '文件夹'
        : [if (entry.size != null) formatBytes(entry.size!), if (visual != null) visual.badge].join(' · ');
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => onHover(),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: Motion.fast,
          margin: const EdgeInsets.symmetric(vertical: 1),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: selected ? c.accent.withValues(alpha: c.isDark ? 0.2 : 0.12) : Colors.transparent,
            borderRadius: BorderRadius.circular(9),
          ),
          child: Row(
            children: [
              Icon(entry.isDirectory ? Icons.folder_rounded : visual!.icon, size: 16, color: tint),
              const SizedBox(width: 8),
              Expanded(
                child: Row(children: [
                  Flexible(
                    flex: 3,
                    child: Text.rich(
                      TextSpan(children: [
                        for (var i = 0; i < entry.name.length; i++)
                          TextSpan(
                            text: entry.name[i],
                            style: hits.contains(i) ? TextStyle(color: c.accent, fontWeight: FontWeight.w700) : null,
                          ),
                        if (entry.isDirectory) TextSpan(text: '/', style: TextStyle(color: c.textTertiary)),
                      ]),
                      style: nameStyle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (fuzzy && entry.parent.isNotEmpty) ...[
                    const SizedBox(width: 10),
                    Flexible(
                      flex: 2,
                      child: PathText(entry.parent, style: monoStyle(context, size: 11, color: c.textTertiary)),
                    ),
                  ],
                ]),
              ),
              const SizedBox(width: 8),
              Text(meta, style: TextStyle(fontSize: 11, color: c.textTertiary)),
              if (selected) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: c.hover,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: c.paneBorder),
                  ),
                  child: Text('Tab', style: monoStyle(context, size: 9.5, color: c.textSecondary)),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
