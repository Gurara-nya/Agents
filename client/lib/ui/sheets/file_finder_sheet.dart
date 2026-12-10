import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/file_links.dart';
import '../../core/format.dart';
import '../../core/fuzzy.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/fit_text.dart';
import '../widgets/orbit_loading.dart';
import '../widgets/toast.dart';
import 'file_preview_sheet.dart';
import 'sheet.dart';

/// 快速打开 / 项目文件（Ctrl+P）：按名称或路径搜索项目文件，或逐级浏览目录；
/// Enter 预览，Ctrl+Enter 把路径插入输入框，右键或长按有更多操作。
Future<void> showFileFinder(BuildContext context, {String? projectId, String? initialDir, String? initialQuery}) {
  final app = AppScope.read(context);
  final pid = projectId ?? (app.roomController == null ? null : app.roomById(app.roomController!.roomId)?.projectId) ?? app.projectId;
  if (pid == null) {
    showToast(context, '还没有打开项目', kind: ToastKind.warning);
    return Future.value();
  }
  final sheet = FileFinderSheet(projectId: pid, initialDir: initialDir ?? '', initialQuery: initialQuery ?? '');
  if (MediaQuery.sizeOf(context).width < 720) {
    return Navigator.of(context).push<void>(MaterialPageRoute(
      builder: (ctx) => Scaffold(backgroundColor: ctx.colors.paneSolid, body: SafeArea(child: sheet)),
    ));
  }
  return showAdaptiveSheet<void>(context, maxWidth: 760, builder: (_) => sheet);
}

class FileFinderSheet extends StatefulWidget {
  const FileFinderSheet({super.key, required this.projectId, this.initialDir = '', this.initialQuery = ''});

  final String projectId;
  final String initialDir;
  final String initialQuery;

  @override
  State<FileFinderSheet> createState() => _FileFinderSheetState();
}

class _FileFinderSheetState extends State<FileFinderSheet> {
  static const _rowHeight = 40.0;
  late String _projectId = widget.projectId;
  late String _dir = widget.initialDir;
  late final _query = TextEditingController(text: widget.initialQuery);
  final _focus = FocusNode();
  final _scroll = ScrollController();
  List<DirEntry> _items = const [];
  List<DirEntry> _recent = const [];
  bool _loading = true;
  bool _truncated = false;
  String? _error;
  int _selected = 0;
  int _seq = 0;
  Timer? _debounce;

  String get _q => _query.text.trim();
  bool get _searching => _q.isNotEmpty;

  /// 当前列表（浏览模式在根目录时，“最近修改”排在前面）。
  List<DirEntry> get _rows => _searching ? _items : [..._recent, ..._items];

  @override
  void initState() {
    super.initState();
    _query.addListener(_onQuery);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String _lastQuery = '';

  void _onQuery() {
    if (_q == _lastQuery) return;
    _lastQuery = _q;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 120), _load);
  }

  Future<void> _load() async {
    final app = AppScope.read(context);
    final seq = ++_seq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      List<DirEntry> items;
      var recent = const <DirEntry>[];
      var truncated = false;
      if (_searching) {
        if (app.canSearchFiles) {
          final r = await app.backend.searchProjectFiles(_projectId, _q, path: _dir.isEmpty ? null : _dir, limit: 80);
          items = r.items;
          truncated = r.truncated || r.total > r.items.length;
        } else {
          // 旧主机没有全项目搜索：在当前目录里按名称筛选。
          final l = await app.backend.listDirectory(_projectId, _dir, limit: 500);
          final scored = <(int, DirEntry)>[
            for (final e in l.items)
              if (fuzzyQueryScore(e.path, e.name, _q) case final s?) (s, e),
          ]..sort((a, b) => b.$1.compareTo(a.$1));
          items = [for (final s in scored) s.$2];
        }
      } else {
        final l = await app.backend.listDirectory(_projectId, _dir, limit: 500);
        items = l.items;
        truncated = l.nextOffset != null;
        if (_dir.isEmpty && app.canSearchFiles) {
          try {
            recent = (await app.backend.searchProjectFiles(_projectId, '', limit: 5)).items;
          } on Object {
            recent = const [];
          }
        }
      }
      if (!mounted || seq != _seq) return;
      setState(() {
        _items = items;
        _recent = recent;
        _truncated = truncated;
        _loading = false;
        _selected = 0;
      });
      if (_scroll.hasClients) _scroll.jumpTo(0);
    } on Object catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() {
        _loading = false;
        _items = const [];
        _recent = const [];
        _error = '$e';
      });
    }
  }

  void _enter(String dir) {
    _dir = dir;
    if (_query.text.isNotEmpty) {
      _lastQuery = '';
      _query.clear();
    }
    _load();
    _focus.requestFocus();
  }

  void _up() {
    if (_dir.isEmpty) return;
    final i = _dir.lastIndexOf('/');
    _enter(i < 0 ? '' : _dir.substring(0, i));
  }

  Project? _project(AppController app) => app.projects.where((p) => p.id == _projectId).firstOrNull;

  ResolvedFileRef _refOf(AppController app, DirEntry e) {
    final root = _project(app)?.path ?? '';
    return ResolvedFileRef(
      rawPath: e.path,
      fileName: e.name,
      label: e.name,
      projectId: _projectId,
      relativePath: e.path,
      localAbsolutePath: root.isEmpty ? null : joinLocalNativePath(root, e.path),
    );
  }

  void _open(DirEntry e) {
    if (e.isDirectory) {
      _enter(e.path);
      return;
    }
    unawaited(showFilePreviewSheet(context, PreviewTarget.projectFile(projectId: _projectId, path: e.path, title: e.name)));
  }

  bool _canInsert(AppController app) => app.roomController != null && app.roomById(app.roomController!.roomId)?.projectId == _projectId;

  void _insert(DirEntry e) {
    final app = AppScope.read(context);
    if (!_canInsert(app)) return;
    app.composerInsert.value = e.isDirectory ? '${e.path}/' : e.path;
    Navigator.maybePop(context);
  }

  Future<void> _copy(DirEntry e) async {
    await Clipboard.setData(ClipboardData(text: e.path));
    if (mounted) showToast(context, '已复制路径：${e.path}');
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final rows = _rows;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      if (rows.isEmpty) return KeyEventResult.handled;
      setState(() => _selected = (_selected + (key == LogicalKeyboardKey.arrowDown ? 1 : -1) + rows.length) % rows.length);
      _reveal();
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      if (rows.isEmpty) return KeyEventResult.handled;
      final e = rows[_selected.clamp(0, rows.length - 1)];
      if (HardwareKeyboard.instance.isControlPressed) {
        _insert(e);
      } else {
        _open(e);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.backspace && _query.text.isEmpty && _dir.isNotEmpty) {
      _up();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _reveal() {
    if (!_scroll.hasClients) return;
    final top = _selected * _rowHeight + (!_searching && _recent.isNotEmpty && _selected >= _recent.length ? 30.0 : 0.0);
    final view = _scroll.position.viewportDimension;
    if (top < _scroll.offset) {
      _scroll.jumpTo(top);
    } else if (top + _rowHeight > _scroll.offset + view) {
      _scroll.jumpTo((top + _rowHeight - view + 30).clamp(0.0, _scroll.position.maxScrollExtent));
    }
  }

  Future<void> _menu(DirEntry e, Offset at) async {
    final app = AppScope.read(context);
    if (e.isDirectory) {
      final c = context.colors;
      final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
      final choice = await showMenu<String>(
        context: context,
        position: RelativeRect.fromRect(Rect.fromLTWH(at.dx, at.dy, 1, 1), Offset.zero & overlay.size),
        color: c.paneSolid,
        items: [
          const PopupMenuItem(value: 'open', height: 36, child: Text('打开文件夹', style: TextStyle(fontSize: 13))),
          if (_canInsert(app))
            const PopupMenuItem(value: 'insert', height: 36, child: Text('插入到输入框', style: TextStyle(fontSize: 13))),
          const PopupMenuItem(value: 'copy', height: 36, child: Text('复制路径', style: TextStyle(fontSize: 13))),
        ],
      );
      if (!mounted) return;
      switch (choice) {
        case 'open':
          _enter(e.path);
        case 'insert':
          _insert(e);
        case 'copy':
          unawaited(_copy(e));
      }
      return;
    }
    await showFileContextMenu(context, at,
        ref: _refOf(app, e), target: PreviewTarget.projectFile(projectId: _projectId, path: e.path, title: e.name));
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final compact = MediaQuery.sizeOf(context).width < 720;
    final project = _project(app);
    final projects = app.projects;
    final rows = _rows;
    return SizedBox(
      height: compact ? double.infinity : MediaQuery.sizeOf(context).height * 0.72,
      child: Focus(
        onKeyEvent: _onKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(compact ? 6 : 18, 12, 10, 6),
              child: Row(children: [
                if (compact)
                  IconButton(icon: const Icon(Icons.arrow_back_rounded), tooltip: '关闭', onPressed: () => Navigator.maybePop(context))
                else
                  Icon(Icons.folder_copy_outlined, size: 19, color: c.accent),
                const SizedBox(width: 8),
                Text('项目文件', style: context.textStyles.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(width: 10),
                Flexible(
                  child: projects.length > 1
                      ? PopupMenuButton<String>(
                          tooltip: '切换项目',
                          onSelected: (id) {
                            setState(() => _projectId = id);
                            _enter('');
                          },
                          itemBuilder: (_) => [
                            for (final p in projects)
                              CheckedPopupMenuItem(value: p.id, checked: p.id == _projectId, child: Text(p.name)),
                          ],
                          child: _ProjectChip(name: project?.name ?? '项目', switchable: true),
                        )
                      : _ProjectChip(name: project?.name ?? '项目', switchable: false),
                ),
                const Spacer(),
                if (!compact) IconAction(icon: Icons.close_rounded, tooltip: '关闭（Esc）', onTap: () => Navigator.maybePop(context)),
              ]),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(compact ? 12 : 18, 2, compact ? 12 : 18, 8),
              child: TextField(
                controller: _query,
                focusNode: _focus,
                autofocus: true,
                style: TextStyle(fontSize: 14, color: c.text),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: c.isDark ? Colors.black.withValues(alpha: 0.22) : Colors.white.withValues(alpha: 0.8),
                  prefixIcon: Icon(Icons.search_rounded, size: 18, color: c.textTertiary),
                  suffixIcon: _query.text.isEmpty
                      ? null
                      : IconButton(
                          icon: Icon(Icons.close_rounded, size: 16, color: c.textTertiary),
                          tooltip: '清空',
                          onPressed: () => _query.clear(),
                        ),
                  hintText: _dir.isEmpty ? '搜索文件名或路径，如 retry、src/sync' : '在 $_dir/ 里搜索',
                  hintStyle: TextStyle(fontSize: 13.5, color: c.textTertiary),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: c.paneBorder)),
                  enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: c.paneBorder)),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: c.accent.withValues(alpha: 0.7)),
                  ),
                  contentPadding: const EdgeInsets.symmetric(vertical: 11),
                ),
              ),
            ),
            _Breadcrumbs(
              root: project?.name ?? '项目',
              dir: _dir,
              onTap: _enter,
              trailing: _searching
                  ? (_loading ? '正在搜索…' : '${_items.length}${_truncated ? '+' : ''} 个结果')
                  : (_loading ? '' : '${_items.length} 项'),
            ),
            Divider(height: 1, color: c.divider),
            Expanded(child: _body(context, app, rows)),
            if (!compact)
              Container(
                padding: const EdgeInsets.fromLTRB(18, 8, 18, 10),
                decoration: BoxDecoration(border: Border(top: BorderSide(color: c.divider))),
                child: FitText(
                  [
                    '↑↓ 选择',
                    'Enter 预览 / 打开文件夹',
                    if (_canInsert(app)) 'Ctrl+Enter 插入到输入框',
                    if (_dir.isNotEmpty) 'Backspace 上一级',
                    'Esc 关闭',
                  ].join(' · '),
                  style: TextStyle(fontSize: 11, color: c.textTertiary),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _body(BuildContext context, AppController app, List<DirEntry> rows) {
    final c = context.colors;
    if (_loading && rows.isEmpty) return const OrbitLoading('正在读取项目文件');
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.folder_off_outlined, size: 34, color: c.warning),
            const SizedBox(height: 10),
            Text('读不到这个目录', style: context.textStyles.titleSmall),
            const SizedBox(height: 6),
            Text(_error!, textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
            const SizedBox(height: 12),
            Wrap(spacing: 8, children: [
              TextButton.icon(onPressed: _load, icon: const Icon(Icons.refresh_rounded, size: 16), label: const Text('重试')),
              if (_dir.isNotEmpty)
                TextButton.icon(onPressed: () => _enter(''), icon: const Icon(Icons.home_outlined, size: 16), label: const Text('回到根目录')),
            ]),
          ]),
        ),
      );
    }
    if (rows.isEmpty) {
      return EmptyHint(
        icon: _searching ? Icons.search_off_rounded : Icons.folder_open_outlined,
        title: _searching ? '没有匹配“$_q”的文件' : '这个文件夹是空的',
        subtitle: _searching
            ? (app.canSearchFiles ? '换个关键词试试，也可以只输入文件名的几个字母' : '当前主机只能在这一层目录里搜索，升级主机后可搜索整个项目')
            : null,
      );
    }
    final recentCount = _searching ? 0 : _recent.length;
    return Scrollbar(
      controller: _scroll,
      child: ListView.builder(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
        itemCount: rows.length + (recentCount > 0 ? 2 : 0),
        itemBuilder: (context, i) {
          if (recentCount > 0 && (i == 0 || i == recentCount + 1)) {
            return _GroupLabel(i == 0 ? '最近修改' : '全部文件');
          }
          final index = recentCount > 0 ? (i <= recentCount ? i - 1 : i - 2) : i;
          final e = rows[index];
          return _FinderRow(
            entry: e,
            query: _q,
            showParent: _searching || index < recentCount,
            selected: index == _selected,
            canInsert: _canInsert(app),
            onHover: () {
              if (_selected != index) setState(() => _selected = index);
            },
            onOpen: () => _open(e),
            onInsert: () => _insert(e),
            onCopy: () => _copy(e),
            onMenu: (at) => _menu(e, at),
          );
        },
      ),
    );
  }
}

class _ProjectChip extends StatelessWidget {
  const _ProjectChip({required this.name, required this.switchable});
  final String name;
  final bool switchable;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(9, 3, 6, 3),
      decoration: BoxDecoration(color: c.hover, borderRadius: BorderRadius.circular(8)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Flexible(child: FitText(name, style: TextStyle(fontSize: 12, color: c.textSecondary, fontWeight: FontWeight.w500))),
        if (switchable) Icon(Icons.expand_more_rounded, size: 16, color: c.textTertiary),
      ]),
    );
  }
}

class _Breadcrumbs extends StatefulWidget {
  const _Breadcrumbs({required this.root, required this.dir, required this.onTap, required this.trailing});
  final String root;
  final String dir;
  final ValueChanged<String> onTap;
  final String trailing;

  @override
  State<_Breadcrumbs> createState() => _BreadcrumbsState();
}

/// 面包屑靠左排列；目录很深放不下时滚到最后一级，始终看得到当前位置。
class _BreadcrumbsState extends State<_Breadcrumbs> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final root = widget.root;
    final dir = widget.dir;
    final onTap = widget.onTap;
    final trailing = widget.trailing;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
    final c = context.colors;
    final parts = dir.isEmpty ? const <String>[] : dir.split('/');
    Widget crumb(String label, String target, {bool last = false}) => Pressable(
          onTap: last ? null : () => onTap(target),
          builder: (context, hi, _) => AnimatedContainer(
            duration: Motion.fast,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(color: hi && !last ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(6)),
            child: Text(label,
                style: TextStyle(
                  fontSize: 12,
                  color: last ? c.text : c.textSecondary,
                  fontWeight: last ? FontWeight.w600 : FontWeight.w400,
                )),
          ),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 18, 6),
      child: Row(children: [
        Expanded(
          child: SingleChildScrollView(
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              Icon(Icons.home_outlined, size: 14, color: c.textTertiary),
              crumb(root, '', last: parts.isEmpty),
              for (var i = 0; i < parts.length; i++) ...[
                Icon(Icons.chevron_right_rounded, size: 14, color: c.textTertiary),
                crumb(parts[i], parts.take(i + 1).join('/'), last: i == parts.length - 1),
              ],
            ]),
          ),
        ),
        const SizedBox(width: 10),
        Text(trailing, style: TextStyle(fontSize: 11, color: c.textTertiary)),
      ]),
    );
  }
}

class _GroupLabel extends StatelessWidget {
  const _GroupLabel(this.label);
  final String label;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
        child: Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: context.colors.textTertiary)),
      );
}

class _FinderRow extends StatefulWidget {
  const _FinderRow({
    required this.entry,
    required this.query,
    required this.showParent,
    required this.selected,
    required this.canInsert,
    required this.onHover,
    required this.onOpen,
    required this.onInsert,
    required this.onCopy,
    required this.onMenu,
  });

  final DirEntry entry;
  final String query;
  final bool showParent;
  final bool selected;
  final bool canInsert;
  final VoidCallback onHover;
  final VoidCallback onOpen;
  final VoidCallback onInsert;
  final VoidCallback onCopy;
  final ValueChanged<Offset> onMenu;

  @override
  State<_FinderRow> createState() => _FinderRowState();
}

class _FinderRowState extends State<_FinderRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final e = widget.entry;
    final visual = e.isDirectory ? null : fileVisualOf(e.name);
    final tint = visual?.color(c.isDark) ?? (c.isDark ? const Color(0xFF7FB4FF) : const Color(0xFF2F6FD6));
    final hits = fuzzyHighlights(e.name, widget.query);
    final meta = [
      if (e.isDirectory) '文件夹' else if (e.size != null) formatBytes(e.size!),
      if (e.modifiedAt != null) relativeLabel(e.modifiedAt!),
    ].join(' · ');
    final touch = MediaQuery.sizeOf(context).width < 720;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        setState(() => _hover = true);
        widget.onHover();
      },
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onOpen,
        onSecondaryTapDown: (d) => widget.onMenu(d.globalPosition),
        onLongPressStart: (d) => widget.onMenu(d.globalPosition),
        child: AnimatedContainer(
          duration: Motion.fast,
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: widget.selected ? c.accent.withValues(alpha: c.isDark ? 0.18 : 0.1) : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(children: [
            Icon(e.isDirectory ? Icons.folder_rounded : visual!.icon, size: 18, color: tint),
            const SizedBox(width: 10),
            // 名称和所在目录占据中间，右侧的大小与时间列对齐。
            Expanded(
              child: Row(children: [
                Flexible(
                  flex: 4,
                  child: Text.rich(
                    TextSpan(children: [
                      for (var i = 0; i < e.name.length; i++)
                        TextSpan(
                          text: e.name[i],
                          style: hits.contains(i) ? TextStyle(color: c.accent, fontWeight: FontWeight.w700) : null,
                        ),
                    ]),
                    style: TextStyle(fontSize: 13.5, color: c.text, fontWeight: FontWeight.w500),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (widget.showParent && e.parent.isNotEmpty) ...[
                  const SizedBox(width: 10),
                  Flexible(flex: 3, child: PathText(e.parent, style: monoStyle(context, size: 11.5, color: c.textTertiary))),
                ],
              ]),
            ),
            const SizedBox(width: 8),
            if ((_hover || widget.selected) && !touch) ...[
              if (widget.canInsert)
                _MiniAction(icon: Icons.input_rounded, tooltip: '插入到输入框（Ctrl+Enter）', onTap: widget.onInsert),
              _MiniAction(icon: Icons.content_copy_rounded, tooltip: '复制路径', onTap: widget.onCopy),
              const SizedBox(width: 6),
            ],
            Text(meta, style: TextStyle(fontSize: 11, color: c.textTertiary)),
            if (e.isDirectory) ...[
              const SizedBox(width: 4),
              Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
            ],
          ]),
        ),
      ),
    );
  }
}

class _MiniAction extends StatelessWidget {
  const _MiniAction({required this.icon, required this.tooltip, required this.onTap});
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => IconAction(icon: icon, tooltip: tooltip, size: 26, iconSize: 14, onTap: onTap);
}
