import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/flow_loading.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';
import '../windows/app_windows.dart';
import 'sheet.dart';

/// F6：圆桌全文搜索命令面板（Ctrl+K），支持范围切换（全部 / 消息 / 过程）、成员筛选、高亮片段与跳转定位。
Future<void> showRoomSearchSheet(BuildContext context, RoomController room) => showAdaptiveSheet<void>(
      context,
      maxWidth: 680,
      builder: (_) => _RoomSearchBody(room: room),
    );

enum _SearchScope {
  all('全部', ['messages', 'process']),
  messages('消息', ['messages']),
  process('过程', ['process']);

  const _SearchScope(this.label, this.scopeKeys);
  final String label;
  final List<String> scopeKeys;
}

class _RoomSearchBody extends StatefulWidget {
  const _RoomSearchBody({required this.room});
  final RoomController room;

  @override
  State<_RoomSearchBody> createState() => _RoomSearchBodyState();
}

class _RoomSearchBodyState extends State<_RoomSearchBody> {
  final _query = TextEditingController();
  final _focus = FocusNode();
  Timer? _debounce;
  _SearchScope _scope = _SearchScope.all;
  String? _authorId;
  bool _loading = false;
  String? _error;
  SearchResult _result = const SearchResult();
  int _selectedIndex = 0;
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    _query.addListener(_onChanged);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged() {
    _debounce?.cancel();
    final q = _query.text.trim();
    if (q.isEmpty) {
      ++_seq;
      setState(() {
        _loading = false;
        _error = null;
        _result = const SearchResult();
        _selectedIndex = 0;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 220), _runSearch);
  }

  Future<void> _runSearch() async {
    final q = _query.text.trim();
    if (q.isEmpty) return;
    final token = ++_seq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.room.backend.searchRoom(
        widget.room.roomId,
        q,
        scopes: _scope.scopeKeys,
        authorIds: _authorId == null ? null : [_authorId!],
        limit: 30,
      );
      if (!mounted || token != _seq) return;
      setState(() {
        _result = res;
        _loading = false;
        _selectedIndex = 0;
      });
    } on Object catch (e) {
      if (!mounted || token != _seq) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _openHit(SearchHit hit) async {
    final nav = Navigator.of(context);
    final rootCtx = nav.context;
    nav.maybePop();
    final resolvedId = hit.messageId ??
        (hit.turnKey != null ? widget.room.byTurnKey(hit.turnKey!)?.value.id : null) ??
        hit.turnKey;
    if (resolvedId == null || resolvedId.isEmpty) return;
    await widget.room.jumpTo(resolvedId);
    if (hit.scope == 'process' && hit.turnKey != null && rootCtx.mounted) {
      final msgNotifier = widget.room.byId(resolvedId) ?? widget.room.byTurnKey(hit.turnKey!);
      if (msgNotifier != null) {
        openTurnDetail(rootCtx, room: widget.room, message: msgNotifier);
      }
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    if (k == LogicalKeyboardKey.escape) {
      Navigator.of(context).maybePop();
      return KeyEventResult.handled;
    }
    if (_result.items.isNotEmpty) {
      if (k == LogicalKeyboardKey.arrowDown) {
        setState(() => _selectedIndex = (_selectedIndex + 1) % _result.items.length);
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowUp) {
        setState(() => _selectedIndex = (_selectedIndex - 1 + _result.items.length) % _result.items.length);
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) {
        unawaited(_openHit(_result.items[_selectedIndex]));
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final room = app.roomById(widget.room.roomId);
    final members = [...?room?.memberIds, userId];

    return Focus(
      onKeyEvent: _onKey,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 580),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 12, 10),
              child: Row(
                children: [
                  Icon(Icons.search_rounded, size: 20, color: c.accent),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _query,
                      focusNode: _focus,
                      autofocus: true,
                      style: TextStyle(fontSize: 15, color: c.text),
                      cursorColor: c.accent,
                      decoration: InputDecoration(
                        isDense: true,
                        border: InputBorder.none,
                        hintText: '搜索「${room?.name ?? '当前圆桌'}」的消息、工具输出与过程记录…',
                        hintStyle: TextStyle(fontSize: 14, color: c.textTertiary),
                      ),
                    ),
                  ),
                  if (_loading)
                    const Padding(
                      padding: EdgeInsets.only(right: 8),
                      child: SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 1.8)),
                    ),
                  if (_query.text.isNotEmpty)
                    IconAction(
                      icon: Icons.backspace_outlined,
                      size: 28,
                      iconSize: 15,
                      tooltip: '清空搜索词',
                      onTap: () => _query.clear(),
                    ),
                  IconAction(
                    icon: Icons.close_rounded,
                    size: 28,
                    iconSize: 17,
                    tooltip: '关闭（Esc）',
                    onTap: () => Navigator.of(context).maybePop(),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: c.divider),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: 210,
                    child: SegmentedPill<_SearchScope>(
                      values: _SearchScope.values,
                      selected: _scope,
                      label: (s) => s.label,
                      height: 30,
                      onChanged: (s) {
                        setState(() => _scope = s);
                        if (_query.text.trim().isNotEmpty) _runSearch();
                      },
                    ),
                  ),
                  _AuthorFilterChip(
                    label: '全部作者',
                    selected: _authorId == null,
                    onTap: () {
                      setState(() => _authorId = null);
                      if (_query.text.trim().isNotEmpty) _runSearch();
                    },
                  ),
                  for (final id in members)
                    _AuthorFilterChip(
                      label: app.nameOf(id),
                      memberId: id,
                      selected: _authorId == id,
                      onTap: () {
                        setState(() => _authorId = _authorId == id ? null : id);
                        if (_query.text.trim().isNotEmpty) _runSearch();
                      },
                    ),
                  if (_result.indexingPending > 0)
                    Tag('索引构建中（剩余 ${_result.indexingPending}）', color: c.warning, filled: true, icon: Icons.sync_rounded),
                ],
              ),
            ),
            Divider(height: 1, color: c.divider),
            Flexible(
              child: _error != null
                  ? Padding(
                      padding: const EdgeInsets.all(24),
                      child: Center(child: Text('搜索失败：$_error', style: TextStyle(fontSize: 13, color: c.danger))),
                    )
                  : _query.text.trim().isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 38, horizontal: 20),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.manage_search_rounded, size: 32, color: c.textTertiary),
                              const SizedBox(height: 8),
                              Text('输入关键字实时检索圆桌消息与过程步骤', style: TextStyle(fontSize: 13, color: c.textSecondary)),
                              const SizedBox(height: 4),
                              Text('↑ / ↓ 选择命中项 · Enter 跳转定位 · Esc 关闭', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                            ],
                          ),
                        )
                      : _result.items.isEmpty && _loading
                          ? const FlowLoading('正在搜索圆桌')
                          : _result.items.isEmpty
                          ? Padding(
                              padding: const EdgeInsets.symmetric(vertical: 38, horizontal: 20),
                              child: Center(
                                child: Text(
                                  '没有找到与「${_query.text.trim()}」匹配的内容',
                                  style: TextStyle(fontSize: 13, color: c.textSecondary),
                                ),
                              ),
                            )
                          : ListView.builder(
                              shrinkWrap: true,
                              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                              itemCount: _result.items.length,
                              itemBuilder: (context, i) => _SearchHitTile(
                                hit: _result.items[i],
                                selected: i == _selectedIndex,
                                onTap: () => _openHit(_result.items[i]),
                              ),
                            ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AuthorFilterChip extends StatelessWidget {
  const _AuthorFilterChip({required this.label, this.memberId, required this.selected, required this.onTap});
  final String label;
  final String? memberId;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.95,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 28,
        padding: EdgeInsets.fromLTRB(memberId == null ? 10 : 4, 0, 10, 0),
        decoration: BoxDecoration(
          color: selected ? c.selection : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: selected ? c.accent.withValues(alpha: 0.45) : c.paneBorder),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (memberId != null) ...[
              MemberAvatar(memberId: memberId!, size: 18, ring: false),
              const SizedBox(width: 5),
            ],
            Text(
              label,
              style: TextStyle(fontSize: 12, fontWeight: selected ? FontWeight.w600 : FontWeight.w400, color: selected ? c.text : c.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchHitTile extends StatelessWidget {
  const _SearchHitTile({required this.hit, required this.selected, required this.onTap});
  final SearchHit hit;
  final bool selected;
  final VoidCallback onTap;

  List<TextSpan> _highlightedSpans(BuildContext context) {
    final c = context.colors;
    final text = hit.snippet;
    if (hit.highlights.isEmpty) return [TextSpan(text: text)];
    final sorted = List<(int, int)>.of(hit.highlights)..sort((a, b) => a.$1.compareTo(b.$1));
    final spans = <TextSpan>[];
    var cursor = 0;
    for (final (rawStart, rawEnd) in sorted) {
      final s = rawStart.clamp(cursor, text.length);
      final e = rawEnd.clamp(s, text.length);
      if (s > cursor) spans.add(TextSpan(text: text.substring(cursor, s)));
      if (e > s) {
        spans.add(TextSpan(
          text: text.substring(s, e),
          style: TextStyle(
            color: c.accent,
            fontWeight: FontWeight.w600,
            backgroundColor: c.accent.withValues(alpha: c.isDark ? 0.22 : 0.14),
          ),
        ));
      }
      cursor = e;
    }
    if (cursor < text.length) spans.add(TextSpan(text: text.substring(cursor)));
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final isProcess = hit.scope == 'process';
    return Pressable(
      onTap: onTap,
      pressScale: 0.99,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
        decoration: BoxDecoration(
          color: selected ? c.selection : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: selected ? c.accent.withValues(alpha: 0.35) : Colors.transparent),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            MemberAvatar(memberId: hit.authorId, size: 28, ring: false),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        app.nameOf(hit.authorId),
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
                      ),
                      const SizedBox(width: 6),
                      Tag(isProcess ? '过程' : '消息', color: isProcess ? c.info : c.accent, filled: true),
                      const Spacer(),
                      Text(relativeLabel(hit.createdAt), style: TextStyle(fontSize: 11, color: c.textTertiary)),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text.rich(
                    TextSpan(children: _highlightedSpans(context)),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, height: 1.45, color: c.textSecondary),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
