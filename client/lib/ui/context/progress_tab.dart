import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/orbit_loading.dart';
import '../windows/app_windows.dart';

/// 本桌回合的工作步骤。较早回合与步骤正文按需加载。
class ProgressTab extends StatefulWidget {
  const ProgressTab({super.key, required this.room});

  final RoomController room;

  @override
  State<ProgressTab> createState() => _ProgressTabState();
}

typedef _Progress = ({
  ValueNotifier<Message> message,
  ProcessStep step,
  DateTime at,
});

class _ProgressTabState extends State<ProgressTab> {
  static const _recentTurns = 16;
  static const _batchSize = 6;

  final _turns = <String, ValueNotifier<Message>>{};
  final _steps = <String, List<ProcessStep>>{};
  final _revisions = <String, int>{};
  final _pending = <String>{};
  final _expanded = <(String, String)>{};
  int _turnLimit = _recentTurns;
  bool _hasHiddenTurns = false;
  bool _hasOlder = false;
  bool _loadingOlder = false;
  Timer? _timer;
  bool _reading = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  @override
  void didUpdateWidget(ProgressTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.room == widget.room) return;
    _detach(oldWidget.room);
    _turns.clear();
    _steps.clear();
    _revisions.clear();
    _pending.clear();
    _expanded.clear();
    _turnLimit = _recentTurns;
    _hasHiddenTurns = _hasOlder = _loadingOlder = false;
    _reading = _failed = false;
    _attach();
  }

  void _attach() {
    widget.room.addListener(_syncTurns);
    widget.room.processEvent.addListener(_onProgress);
    _syncTurns();
  }

  void _detach(RoomController room) {
    room.removeListener(_syncTurns);
    room.processEvent.removeListener(_onProgress);
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    _detach(widget.room);
    super.dispose();
  }

  void _syncTurns() {
    final room = widget.room;
    final visible = <String, ValueNotifier<Message>>{};
    var hasHiddenTurns = false;
    for (var index = 0; index < room.count; index++) {
      final notifier = room.newest(index);
      final message = notifier.value;
      final ref = message.processRef;
      if (ref == null ||
          message.isUser ||
          message.isEvent ||
          message.authorId == orchestratorId) {
        continue;
      }
      if (message.isStreaming ||
          visible.length < _turnLimit ||
          _turns.containsKey(ref.turnKey)) {
        visible[ref.turnKey] = notifier;
      } else {
        hasHiddenTurns = true;
      }
    }
    final hasOlder = hasHiddenTurns || room.hasMoreHistory;
    final changed =
        _hasOlder != hasOlder ||
        _turns.length != visible.length ||
        visible.keys.any((key) => !_turns.containsKey(key));
    _hasHiddenTurns = hasHiddenTurns;
    _hasOlder = hasOlder;
    _turns
      ..clear()
      ..addAll(visible);
    _steps.removeWhere((key, _) => !visible.containsKey(key));
    _revisions.removeWhere((key, _) => !visible.containsKey(key));
    _pending.removeWhere((key) => !visible.containsKey(key));
    _expanded.removeWhere((id) => !visible.containsKey(id.$1));
    for (final entry in visible.entries) {
      final revision = entry.value.value.processRef?.summary?.revision ?? 0;
      if (_revisions[entry.key] != revision) {
        _revisions[entry.key] = revision;
        _pending.add(entry.key);
      }
    }
    _schedule();
    if (changed && mounted) setState(() {});
  }

  Future<void> _showOlder() async {
    if (_loadingOlder) return;
    final room = widget.room;
    if (!_hasHiddenTurns) {
      setState(() => _loadingOlder = true);
      await room.loadOlderHistory();
      if (!mounted || widget.room != room) return;
      setState(() => _loadingOlder = false);
    }
    _turnLimit = _turns.length + _recentTurns;
    _syncTurns();
  }

  void _onProgress() {
    final key = widget.room.processEvent.value?.turnKey;
    if (key == null || !_turns.containsKey(key)) return;
    _pending.add(key);
    _schedule();
  }

  void _schedule() {
    if (_reading || _timer != null || _pending.isEmpty) return;
    _timer = Timer(const Duration(milliseconds: 240), _refresh);
  }

  Future<List<ProcessStep>> _load(RoomController room, String key) async {
    final steps = <ProcessStep>[];
    int? offset = 0;
    while (offset != null) {
      final page = await room.backend.processSteps(
        room.roomId,
        key,
        offset: offset,
      );
      steps.addAll(page.items);
      offset = page.nextOffset;
    }
    return steps;
  }

  Future<void> _refresh() async {
    _timer = null;
    if (!mounted || _pending.isEmpty) return;
    final room = widget.room;
    final keys = _pending.take(_batchSize).toList();
    _pending.removeAll(keys);
    _reading = true;
    final snapshots = await Future.wait(
      keys.map((key) async {
        try {
          return (key, await _load(room, key));
        } on Object {
          return (key, null);
        }
      }),
    );
    if (!mounted || widget.room != room) return;
    setState(() {
      _reading = false;
      _failed = snapshots.any((snapshot) => snapshot.$2 == null);
      for (final (key, steps) in snapshots) {
        if (steps != null && _turns.containsKey(key)) _steps[key] = steps;
      }
    });
    _schedule();
  }

  @override
  Widget build(BuildContext context) {
    final olderButton = _hasOlder || _loadingOlder
        ? TextButton(
            onPressed: _loadingOlder ? null : _showOlder,
            child: Text(_loadingOlder ? '正在加载…' : '加载更早的进度'),
          )
        : null;
    final entries =
        <_Progress>[
          for (final snapshot in _steps.entries)
            if (_turns[snapshot.key] case final message?)
              for (final step in snapshot.value)
                (
                  message: message,
                  step: step,
                  at:
                      step.startedAt ??
                      step.updatedAt ??
                      message.value.createdAt,
                ),
        ]..sort((a, b) {
          final time = b.at.compareTo(a.at);
          return time != 0 ? time : b.step.id.compareTo(a.step.id);
        });
    if (entries.isEmpty) {
      if (_reading || _pending.isNotEmpty) {
        return const Center(child: OrbitLoading('正在读取进度'));
      }
      if (_failed) {
        return Center(
          child: TextButton(
            onPressed: () {
              _pending.addAll(_turns.keys);
              setState(() => _failed = false);
              _schedule();
            },
            child: const Text('进度读取失败，重试'),
          ),
        );
      }
      return Center(child: olderButton ?? const Text('还没有工作过程'));
    }
    return ListView.separated(
      reverse: true,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      itemCount: entries.length + (olderButton == null ? 0 : 1),
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        if (index == entries.length) return Center(child: olderButton!);
        final entry = entries[index];
        final turn = entry.message.value.processRef!.turnKey;
        final id = (turn, entry.step.id);
        return _ProgressCard(
          key: ValueKey(id),
          room: widget.room,
          entry: entry,
          expanded: _expanded.contains(id),
          onToggle: () {
            setState(() {
              if (!_expanded.remove(id)) {
                _expanded.add(id);
                widget.room.process(turn).ensureDetail(entry.step);
              }
            });
          },
        );
      },
    );
  }
}

class _ProgressCard extends StatelessWidget {
  const _ProgressCard({
    super.key,
    required this.room,
    required this.entry,
    required this.expanded,
    required this.onToggle,
  });

  final RoomController room;
  final _Progress entry;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final colors = context.colors;
    final member = entry.message.value.authorId;
    final name = app.nameOf(member);
    final ink = memberStyle(member).ink(colors.isDark);
    final step = entry.step;
    final title = switch (step.kind) {
      'summary' => '模型公开摘要',
      'narration' => step.title == '阶段性回答' ? step.title : '过程回复',
      _ => step.title.isEmpty ? ProcessGroups.title(step.group) : step.title,
    };
    final process = expanded
        ? room.process(entry.message.value.processRef!.turnKey)
        : null;
    return Container(
      decoration: BoxDecoration(
        color: colors.cardHigh,
        border: Border(left: BorderSide(color: ink, width: 2)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Pressable(
                  tooltip: '${expanded ? '折叠' : '展开'} $title',
                  onTap: onToggle,
                  pressScale: 1,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 7, 2, 7),
                    child: Row(
                      children: [
                        Icon(
                          expanded
                              ? Icons.expand_more_rounded
                              : Icons.chevron_right_rounded,
                          size: 16,
                          color: ink,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '$name · $title',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: ink,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 12,
                                ),
                              ),
                              Text(
                                '${ProcessGroups.title(step.group)} · ${step.status.label} · ${clockLabel(entry.at)}',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: colors.textTertiary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              IconAction(
                icon: Icons.open_in_full_rounded,
                size: 30,
                iconSize: 15,
                tooltip: '打开 $name 的完整工作过程',
                onTap: () => openTurnDetail(
                  context,
                  room: room,
                  message: entry.message,
                  tab: 1,
                ),
              ),
              const SizedBox(width: 2),
            ],
          ),
          AnimatedSize(
            alignment: Alignment.topCenter,
            duration: Motion.medium,
            child: process == null
                ? const SizedBox.shrink()
                : ListenableBuilder(
                    listenable: process,
                    builder: (context, _) {
                      final detail = process.details[step.id];
                      final preview = step.preview?.trim() ?? '';
                      final text =
                          detail == null ||
                              detail.resumeOffset < preview.runes.length
                          ? preview
                          : detail.text.trim();
                      final metadata =
                          (detail?.step.attributes ?? step.attributes).entries
                              .map((item) => '${item.key}  ${item.value}')
                              .join('\n');
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(28, 0, 10, 9),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SelectionArea(
                              child: Text(
                                text.isNotEmpty
                                    ? text
                                    : (metadata.isNotEmpty
                                          ? metadata
                                          : '没有附加内容'),
                                style: TextStyle(
                                  fontSize: 12.5,
                                  height: 1.45,
                                  color: colors.text,
                                ),
                              ),
                            ),
                            if (process.failedDetails.contains(step.id) ||
                                (detail?.nextOffset != null) ||
                                (detail != null &&
                                    detail.resumeOffset < step.detailLength))
                              TextButton(
                                onPressed: () => unawaited(
                                  process.loadDetail(
                                    step.id,
                                    more: !process.failedDetails.contains(
                                      step.id,
                                    ),
                                  ),
                                ),
                                child: Text(
                                  process.failedDetails.contains(step.id)
                                      ? '重试读取'
                                      : '读取更多',
                                ),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
