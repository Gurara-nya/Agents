import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/markdown_text.dart';
import '../widgets/orbit_loading.dart';
import '../widgets/reading_pane.dart';
import '../windows/app_windows.dart';

/// 本桌回合的工作步骤。较早回合与步骤正文按需加载。
class ProgressTab extends StatefulWidget {
  const ProgressTab({super.key, required this.room});

  final RoomController room;

  @override
  State<ProgressTab> createState() => _ProgressTabState();
}

/// Host pages are in sequence order. Keep adjacent activity together even when
/// another member is working at the same time. Never fold a decision or error
/// into a successful batch.
bool _attention(ProcessStep step) =>
    step.status.isBad ||
    step.status == StepStatus.waiting ||
    step.status == StepStatus.uncertain ||
    step.status == StepStatus.cancelled;

bool _prose(ProcessStep step) => step.kind == 'summary' || step.kind == 'narration';

String _title(ProcessStep step) => step.title.isEmpty ? ProcessGroups.title(step.group) : step.title;

List<List<ProcessStep>> _batches(List<ProcessStep> steps) {
  final result = <List<ProcessStep>>[];
  for (final step in steps) {
    final group = result.lastOrNull;
    final head = group?.first;
    if (group != null &&
        head != null &&
        !_attention(step) &&
        !_attention(head) &&
        !_prose(head) &&
        !_prose(step) &&
        head.group != 'approvals' &&
        ((step.kind == 'toolProgress' && group.last.kind == 'tool' && step.parentId == group.last.id) ||
            (head.group == step.group &&
                (step.group != 'progress' || step.kind == head.kind) &&
                step.parentId == head.parentId))) {
      group.add(step);
    } else {
      result.add([step]);
    }
  }
  return result;
}

class _ProgressTabState extends State<ProgressTab> {
  static const _recentTurns = 16;
  static const _batchSize = 6;

  final _turns = <String, ValueNotifier<Message>>{};
  final _steps = <String, List<ProcessStep>>{};
  final _revisions = <String, int>{};
  final _pending = <String>{};
  final _reading = <String>{};
  final _failed = <String>{};
  final _tiles = <String, _TimelineTurn>{};
  final _offsets = <String, int>{};
  final _lastActivity = <String, DateTime>{};
  final _positions = <String, int>{};
  bool _follow = true;
  final _expanded = <(String, String)>{};
  final _openBatches = <(String, String)>{};
  final _unfolded = <String, bool>{};
  int _turnLimit = _recentTurns;
  bool _hasHiddenTurns = false;
  bool _hasOlder = false;
  bool _loadingOlder = false;
  Timer? _timer;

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
    _reading.clear();
    _failed.clear();
    _tiles.clear();
    _offsets.clear();
    _lastActivity.clear();
    _positions.clear();
    _follow = true;
    _expanded.clear();
    _openBatches.clear();
    _unfolded.clear();
    _turnLimit = _recentTurns;
    _hasHiddenTurns = _hasOlder = _loadingOlder = false;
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
      if (ref == null || message.isUser || message.isEvent || message.authorId == orchestratorId) {
        continue;
      }
      if (message.isStreaming || visible.length < _turnLimit) {
        visible[ref.turnKey] = notifier;
      } else {
        hasHiddenTurns = true;
      }
    }
    final hasOlder = hasHiddenTurns || room.hasMoreHistory;
    final changed =
        _hasOlder != hasOlder || _turns.length != visible.length || visible.keys.any((key) => !_turns.containsKey(key));
    _hasHiddenTurns = hasHiddenTurns;
    _hasOlder = hasOlder;
    _turns
      ..clear()
      ..addAll(visible);
    _steps.removeWhere((key, _) => !visible.containsKey(key));
    _revisions.removeWhere((key, _) => !visible.containsKey(key));
    _pending.removeWhere((key) => !visible.containsKey(key));
    _failed.removeWhere((key) => !visible.containsKey(key));
    _tiles.removeWhere((key, _) => !visible.containsKey(key));
    _offsets.removeWhere((key, _) => !visible.containsKey(key));
    _lastActivity.removeWhere((key, _) => !visible.containsKey(key));
    _expanded.removeWhere((id) => !visible.containsKey(id.$1));
    _openBatches.removeWhere((id) => !visible.containsKey(id.$1));
    _unfolded.removeWhere((key, _) => !visible.containsKey(key));
    for (final entry in visible.entries) {
      final revision = entry.value.value.processRef?.summary?.revision ?? 0;
      if (!_revisions.containsKey(entry.key) || _revisions[entry.key]! < revision) {
        _revisions[entry.key] = revision;
        _offsets[entry.key] = 0;
        _pending.add(entry.key);
      }
    }
    _schedule();
    if (changed && mounted) setState(() {});
  }

  Future<void> _showOlder() async {
    if (_loadingOlder) return;
    _follow = false;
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
    final event = widget.room.processEvent.value;
    if (event == null || !_turns.containsKey(event.turnKey)) return;
    final key = event.turnKey;
    final previous = _steps[key] ?? const <ProcessStep>[];
    final changed = <String>{
      ?event.stepId,
      for (final item in event.changed)
        if (item['stepId'] case final String id) id,
    };
    var start = 0;
    if (!event.overflow && changed.isNotEmpty && event.state != 'done') {
      start = previous.indexWhere((step) => changed.contains(step.id));
      if (start < 0) start = previous.length;
    }
    if ((_offsets[key] ?? previous.length) >= start) _offsets[key] = start;
    if (event.revision > (_revisions[key] ?? 0)) _revisions[key] = event.revision;
    _pending.add(key);
    _schedule();
  }

  void _schedule() {
    if (_timer != null || _reading.length >= _batchSize || !_pending.any((key) => !_reading.contains(key))) return;
    _timer = Timer(const Duration(milliseconds: 240), _refresh);
  }

  void _retry() {
    setState(() {
      for (final key in _failed) {
        _offsets[key] = 0;
        _pending.add(key);
      }
      _failed.clear();
    });
    _schedule();
  }

  Future<List<ProcessStep>> _load(RoomController room, String key) async {
    final start = _offsets.remove(key) ?? 0;
    final steps = <ProcessStep>[if (start > 0) ...?_steps[key]?.take(start)];
    int? offset = steps.length;
    while (offset != null) {
      final page = await room.backend.processSteps(room.roomId, key, offset: offset);
      if (!mounted || widget.room != room || !_turns.containsKey(key)) return const [];
      steps.addAll(page.items);
      if (page.nextOffset != null && page.nextOffset! <= offset) throw StateError('工作过程分页游标没有前进');
      offset = page.nextOffset;
    }
    return steps;
  }

  void _refresh() {
    _timer = null;
    if (!mounted || _pending.isEmpty) return;
    final keys = _pending.where((key) => !_reading.contains(key)).take(_batchSize - _reading.length).toList();
    _pending.removeAll(keys);
    _reading.addAll(keys);
    for (final key in keys) {
      unawaited(_readTurn(widget.room, key));
    }
  }

  // A slow history page must not hold up the latest activity from other seats.
  Future<void> _readTurn(RoomController room, String key) async {
    List<ProcessStep>? steps;
    try {
      steps = await _load(room, key);
    } on Object {
      // Keep the last good snapshot until this turn can be read again.
    }
    if (!mounted || widget.room != room) return;
    _reading.remove(key);
    if (_turns.containsKey(key)) {
      if (steps == null) {
        _failed.add(key);
        _offsets[key] = 0;
      } else {
        _failed.remove(key);
        _steps[key] = steps;
        var latest = _turns[key]!.value.createdAt;
        for (final step in steps) {
          final at = step.updatedAt ?? step.finishedAt ?? step.startedAt;
          if (at != null && at.isAfter(latest)) latest = at;
        }
        _lastActivity[key] = latest;
      }
      setState(() {});
    }
    _schedule();
  }

  @override
  Widget build(BuildContext context) {
    final olderButton = _hasOlder || _loadingOlder
        ? TextButton(onPressed: _loadingOlder ? null : _showOlder, child: Text(_loadingOlder ? '正在加载…' : '加载更早的进度'))
        : null;
    final entries = _turns.keys.where((key) => _steps[key]?.isNotEmpty == true).toList();
    DateTime start(String key) => _steps[key]!.first.startedAt ?? _turns[key]!.value.createdAt;
    final previous = _positions.keys.where(_steps.containsKey).firstOrNull;
    final firstStart = previous == null || _steps[previous]!.isEmpty ? null : start(previous);
    int rank(String key) =>
        _positions[key] ?? (firstStart != null && start(key).isBefore(firstStart) ? -1 : _positions.length);
    entries.sort((a, b) {
      if (!_follow && _positions.isNotEmpty) {
        final order = rank(a).compareTo(rank(b));
        if (order != 0) return order;
      }
      final order = _lastActivity[a]!.compareTo(_lastActivity[b]!);
      return order == 0 ? a.compareTo(b) : order;
    });
    _positions
      ..clear()
      ..addEntries(entries.asMap().entries.map((e) => MapEntry(e.value, e.key)));
    if (entries.isEmpty) {
      if (_reading.isNotEmpty || _pending.isNotEmpty) {
        return const Center(child: OrbitLoading('正在读取进度'));
      }
      if (_failed.isNotEmpty) {
        return Center(
          child: TextButton(onPressed: _retry, child: const Text('进度读取失败，重试')),
        );
      }
      return Center(child: olderButton ?? const Text('还没有工作过程'));
    }
    final extra = olderButton == null ? 0 : 1;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 0),
          child: Row(
            children: [
              Expanded(
                child: _failed.isNotEmpty
                    ? TextButton(
                        onPressed: _retry,
                        child: Text('重试 ${_failed.length} 个回合', maxLines: 1, overflow: TextOverflow.ellipsis),
                      )
                    : Text(
                        _follow ? '正在跟随' : '已暂停跟随',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: context.colors.textSecondary),
                      ),
              ),
              FollowLatestButton(active: _follow, onTap: () => setState(() => _follow = !_follow)),
            ],
          ),
        ),
        Expanded(
          child: FollowScroll(
            key: ValueKey(widget.room.roomId),
            active: _follow,
            onPause: () => setState(() => _follow = false),
            builder: (controller) => ListView.builder(
              controller: controller,
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
              itemCount: entries.length + extra,
              findChildIndexCallback: (key) {
                final index = _positions[(key as ValueKey<String>).value];
                return index == null ? null : index + extra;
              },
              itemBuilder: (context, i) {
                if (i < extra) return Center(child: olderButton!);
                final index = i - extra;
                final turn = entries[index];
                final steps = _steps[turn]!;
                final message = _turns[turn]!;
                final open =
                    _unfolded[turn] ?? (steps.length <= 4 || (message.value.isStreaming && steps.length <= 32));
                final prior = _tiles[turn];
                final last = index == entries.length - 1;
                if (prior != null &&
                    identical(prior.steps, steps) &&
                    identical(prior.message, message) &&
                    prior.open == open &&
                    prior.first == (index == 0) &&
                    prior.last == last &&
                    prior.follow == (_follow && last)) {
                  return prior;
                }
                return _tiles[turn] = _TimelineTurn(
                  key: ValueKey(turn),
                  message: message,
                  room: widget.room,
                  start: start(turn),
                  first: index == 0,
                  last: last,
                  follow: _follow && last,
                  steps: steps,
                  open: open,
                  onToggle: () => setState(() {
                    _follow = false;
                    _unfolded[turn] = !open;
                  }),
                  batchOpen: (step) => _openBatches.contains((turn, step.id)),
                  onBatch: (step) => setState(() {
                    _tiles.remove(turn);
                    _follow = false;
                    _unfolded[turn] = true;
                    final id = (turn, step.id);
                    if (!_openBatches.remove(id)) _openBatches.add(id);
                  }),
                  expanded: (step) => _expanded.contains((turn, step.id)),
                  onStep: (step) => setState(() {
                    _tiles.remove(turn);
                    _follow = false;
                    _unfolded[turn] = true;
                    final id = (turn, step.id);
                    if (!_expanded.remove(id)) {
                      _expanded.add(id);
                      widget.room.process(turn).ensureDetail(step);
                    }
                  }),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _TimelineTurn extends StatelessWidget {
  const _TimelineTurn({
    super.key,
    required this.room,
    required this.message,
    required this.steps,
    required this.start,
    required this.first,
    required this.last,
    required this.follow,
    required this.open,
    required this.onToggle,
    required this.batchOpen,
    required this.onBatch,
    required this.expanded,
    required this.onStep,
  });

  final RoomController room;
  final ValueNotifier<Message> message;
  final List<ProcessStep> steps;
  final DateTime start;
  final bool first, last, open, follow;
  final VoidCallback onToggle;
  final bool Function(ProcessStep) batchOpen, expanded;
  final ValueChanged<ProcessStep> onBatch, onStep;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final member = message.value.authorId;
    final name = AppScope.of(context).nameOf(member);
    final ink = memberStyle(member).ink(c.isDark);
    final issue = steps.reversed.where(_attention).firstOrNull;
    final live = steps.reversed.where((s) => s.status.isLive).firstOrNull;
    final focus = steps.reversed.where(_prose).firstOrNull ?? issue ?? live ?? steps.last;
    final status = issue?.status ?? live?.status ?? steps.last.status;
    final tone = status.isBad
        ? c.danger
        : issue != null
        ? c.warning
        : status.isLive
        ? ink
        : c.textSecondary;
    final counts = <String, int>{};
    for (final step in steps) {
      counts.update(step.group, (n) => n + 1, ifAbsent: () => 1);
    }
    final summary = [
      for (final (key, label) in const [('tools', '工具'), ('changes', '变更'), ('progress', '进度'), ('approvals', '审批')])
        if (counts.containsKey(key)) '$label ${counts[key]}',
    ].join(' · ');
    final turn = message.value.processRef!.turnKey;
    Widget prose(ProcessStep step) =>
        _Detail(key: ValueKey(step.id), room: room, turn: turn, step: step, follow: follow && step.status.isLive);
    Widget row(ProcessStep step) => _prose(step)
        ? prose(step)
        : _StepRow(
            key: ValueKey(step.id),
            step: step,
            title: _title(step),
            open: expanded(step),
            onToggle: () => onStep(step),
            body: () => _Detail(room: room, turn: turn, step: step),
          );
    Widget batch(List<ProcessStep> list) {
      if (list.length == 1) return row(list.single);
      final head = list.first;
      return _StepRow(
        key: ValueKey(('group', head.id)),
        step: list.reversed.where((s) => s.status.isLive).firstOrNull ?? list.last,
        title: '${ProcessGroups.title(head.group)}（${list.length} 步）',
        open: batchOpen(head),
        onToggle: () => onBatch(head),
        body: () => Padding(
          padding: const EdgeInsets.only(left: 14),
          child: Column(children: list.map(row).toList()),
        ),
      );
    }

    return Stack(
      children: [
        if (!first)
          Positioned(
            left: 13,
            top: 0,
            height: 8,
            child: ColoredBox(color: c.glassRim, child: const SizedBox(width: 1)),
          ),
        if (!last)
          Positioned(
            left: 13,
            top: 36,
            bottom: 0,
            width: 1,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [ink.withValues(alpha: .5), c.glassRim],
                ),
              ),
            ),
          ),
        Positioned(left: 1, top: 9, child: MemberAvatar(memberId: member, size: 25, ring: false)),
        Padding(
          padding: const EdgeInsets.fromLTRB(38, 5, 0, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Pressable(
                      tooltip: open ? '收起本回合' : '展开本回合',
                      onTap: onToggle,
                      child: Row(
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: ink),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Flexible(
                                  child: Text(
                                    clockLabel(start),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 11, color: c.textSecondary),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Text('${steps.length} 步', style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
                          _Chevron(open: open),
                        ],
                      ),
                    ),
                  ),
                  IconAction(
                    icon: Icons.open_in_full_rounded,
                    size: 30,
                    iconSize: 14,
                    tooltip: '打开 $name 的完整工作过程',
                    onTap: () => openTurnDetail(context, room: room, message: message, tab: 1),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  color: Color.alphaBlend(ink.withValues(alpha: .035), c.card),
                  border: Border.all(color: c.paneBorder),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _Reveal(
                        open: !open,
                        body: () => Pressable(
                          onTap: onToggle,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 5),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (_prose(focus))
                                  prose(focus)
                                else
                                  Text(
                                    _title(focus),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 13, color: c.text, fontWeight: FontWeight.w500),
                                  ),
                                const SizedBox(height: 6),
                                if (issue != null && issue != focus)
                                  Text(
                                    _title(issue),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 12, color: tone),
                                  ),
                                Row(
                                  children: [
                                    Icon(_statusIcon(status), size: 14, color: tone),
                                    const SizedBox(width: 4),
                                    Text(
                                      status.label,
                                      style: TextStyle(fontSize: 11.5, color: tone, fontWeight: FontWeight.w500),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Text(
                                        summary,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      _Reveal(
                        open: open,
                        body: () => Column(children: _batches(steps).map(batch).toList()),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

IconData _statusIcon(StepStatus status) => switch (status) {
  StepStatus.done => Icons.check_circle_outline_rounded,
  StepStatus.waiting || StepStatus.pending => Icons.schedule_rounded,
  StepStatus.running => Icons.motion_photos_on_rounded,
  StepStatus.cancelled => Icons.block_rounded,
  _ => Icons.error_outline_rounded,
};

class _StepRow extends StatelessWidget {
  const _StepRow({
    super.key,
    required this.step,
    required this.title,
    required this.open,
    required this.onToggle,
    required this.body,
  });
  final ProcessStep step;
  final String title;
  final bool open;
  final VoidCallback onToggle;
  final Widget Function() body;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = step.status;
    final color = status.isBad
        ? c.danger
        : _attention(step)
        ? c.warning
        : status.isLive
        ? c.accent
        : c.textSecondary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Pressable(
          tooltip: '${open ? '折叠' : '展开'} $title',
          onTap: onToggle,
          pressScale: .99,
          builder: (context, hi, _) => AnimatedContainer(
            duration: Motion.fast,
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
            decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(8)),
            child: Row(
              children: [
                Icon(_statusIcon(status), size: 14, color: color),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, color: c.text),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  status == StepStatus.done && step.startedAt != null
                      ? clockLabel(step.startedAt!).split(' ').last
                      : status.label,
                  style: TextStyle(fontSize: 11, color: color),
                ),
                _Chevron(open: open),
              ],
            ),
          ),
        ),
        _Reveal(open: open, body: body),
      ],
    );
  }
}

class _Chevron extends StatelessWidget {
  const _Chevron({required this.open});
  final bool open;

  @override
  Widget build(BuildContext context) => AnimatedRotation(
    turns: open ? .25 : 0,
    duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
    curve: Motion.emphasized,
    child: Icon(Icons.chevron_right_rounded, size: 17, color: context.colors.textSecondary),
  );
}

/// Keep the departing body mounted until it has completely folded away.
class _Reveal extends StatelessWidget {
  const _Reveal({required this.open, required this.body});
  final bool open;
  final Widget Function() body;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(end: open ? 1 : 0),
    duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
    curve: Motion.emphasized,
    child: Builder(builder: (_) => body()),
    builder: (_, t, child) => t == 0 && !open
        ? const SizedBox.shrink()
        : ClipRect(
            child: Align(
              alignment: Alignment.topLeft,
              heightFactor: t,
              child: IgnorePointer(
                ignoring: !open,
                child: Opacity(opacity: t, child: child),
              ),
            ),
          ),
  );
}

class _Detail extends StatelessWidget {
  const _Detail({super.key, required this.room, required this.turn, required this.step, this.follow = false});
  final RoomController room;
  final String turn;
  final ProcessStep step;
  final bool follow;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final process = room.process(turn);
    final inline = _prose(step);
    final preview = step.preview?.trim() ?? '';
    if (inline && step.hasText && (preview.isEmpty || step.detailLength > preview.runes.length)) {
      process.ensureProgressText(step);
    }
    return ListenableBuilder(
      listenable: process,
      builder: (context, _) {
        final detail = step.hasText ? process.details[step.id] : null;
        final text =
            detail == null ||
                detail.resumeOffset < preview.runes.length ||
                (inline && preview.isNotEmpty && step.detailLength <= preview.runes.length)
            ? preview
            : detail.text.trim();
        final metadata = inline || text.isNotEmpty
            ? ''
            : (detail?.step.attributes ?? step.attributes).entries
                  .map((item) => '${item.key}  ${item.value}')
                  .join('\n');
        return Padding(
          padding: inline ? const EdgeInsets.symmetric(vertical: 7) : const EdgeInsets.fromLTRB(21, 0, 2, 9),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ReadingPane(
                maxHeight: 216,
                follow: follow,
                child: SelectionArea(
                  child: inline && (text.contains('`') || text.contains('**') || text.contains('://'))
                      ? MarkdownText(text, room: room, turnKey: turn, fontSize: 13, color: colors.text)
                      : Text(
                          text.isNotEmpty
                              ? text
                              : (metadata.isNotEmpty
                                    ? metadata
                                    : inline && step.hasText
                                    ? '正在读取…'
                                    : '没有附加内容'),
                          style: TextStyle(fontSize: inline ? 13 : 12.5, height: 1.55, color: colors.text),
                        ),
                ),
              ),
              if (process.failedDetails.contains(step.id) ||
                  (detail?.nextOffset != null) ||
                  (detail != null && detail.resumeOffset < step.detailLength))
                TextButton(
                  onPressed: () =>
                      unawaited(process.loadDetail(step.id, more: !process.failedDetails.contains(step.id))),
                  child: Text(process.failedDetails.contains(step.id) ? '重试读取' : '读取更多'),
                ),
            ],
          ),
        );
      },
    );
  }
}
