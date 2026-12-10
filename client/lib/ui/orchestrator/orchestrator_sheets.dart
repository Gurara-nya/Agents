import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/orbit_loading.dart';

/// 打开「分工习惯与沉淀建议」弹窗（全局默认 + 本圆桌覆盖）。
Future<void> showOrchestratorHabitsSheet(BuildContext context, {String? roomId}) {
  return showDialog<void>(
    context: context,
    builder: (_) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680, maxHeight: 620),
        child: _HabitsSheetBody(roomId: roomId),
      ),
    ),
  );
}

class _HabitsSheetBody extends StatefulWidget {
  const _HabitsSheetBody({this.roomId});
  final String? roomId;

  @override
  State<_HabitsSheetBody> createState() => _HabitsSheetBodyState();
}

class _HabitsSheetBodyState extends State<_HabitsSheetBody> {
  bool _roomScope = false;
  bool _loading = true;
  bool _saving = false;
  String? _error;
  OrchestratorHabits? _hostHabits;
  OrchestratorHabits? _roomHabits;
  List<HabitSuggestion> _suggestions = const [];
  final _editor = TextEditingController();
  bool _resolving = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  @override
  void dispose() {
    _editor.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted) return;
    final app = AppScope.read(context);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final results = await Future.wait<Object?>([
        app.backend.getOrchestratorHabits(),
        if (widget.roomId != null) app.backend.getOrchestratorHabits(roomId: widget.roomId),
        app.backend.listHabitSuggestions(roomId: widget.roomId),
      ]);
      if (!mounted) return;
      _hostHabits = results[0] as OrchestratorHabits;
      _roomHabits = widget.roomId != null ? results[1] as OrchestratorHabits : null;
      _suggestions = (widget.roomId != null ? results[2] : results[1]) as List<HabitSuggestion>;
      _editor.text = (_roomScope ? _roomHabits?.markdown : _hostHabits?.markdown) ?? '';
    } on Object catch (e) {
      if (mounted) _error = '$e';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _switchScope(bool roomScope) {
    if (_saving || _roomScope == roomScope) return;
    setState(() {
      _roomScope = roomScope;
      _editor.text = (_roomScope ? _roomHabits?.markdown : _hostHabits?.markdown) ?? '';
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    final app = AppScope.read(context);
    final savingRoomScope = _roomScope;
    final cur = savingRoomScope ? _roomHabits : _hostHabits;
    if (cur == null) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final updated = await app.backend.putOrchestratorHabits(
        _editor.text,
        roomId: savingRoomScope ? widget.roomId : null,
        etag: cur.etag,
      );
      if (!mounted) return;
      setState(() {
        if (savingRoomScope) {
          _roomHabits = updated;
        } else {
          _hostHabits = updated;
        }
      });
    } on BackendException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _resolveSuggestion(HabitSuggestion s, String decision) async {
    if (_resolving) return;
    final app = AppScope.read(context);
    setState(() {
      _resolving = true;
      _error = null;
    });
    try {
      await app.backend.resolveHabitSuggestion(s.id, decision: decision, scope: _roomScope ? 'room' : 'host');
      if (!mounted) return;
      await _load();
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _resolving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: c.paneSolid,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: c.divider),
        ),
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.auto_awesome_rounded, color: c.accent, size: 20),
                const SizedBox(width: 8),
                Text('指挥者分工习惯', style: context.textStyles.titleMedium),
                const Spacer(),
                IconButton(onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close_rounded)),
              ],
            ),
            Text(
              '用自然语言写下你的分工偏好。当你未明确指定负责人或交流轮次时，指挥者按此自动补全并在安排卡标注。',
              style: TextStyle(fontSize: 12.5, color: c.textSecondary),
            ),
            const SizedBox(height: 12),
            if (widget.roomId != null)
              Row(
                children: [
                  ChoiceChip(
                    label: const Text('全局默认习惯'),
                    selected: !_roomScope,
                    onSelected: _saving ? null : (_) => _switchScope(false),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('仅本圆桌覆盖'),
                    selected: _roomScope,
                    onSelected: _saving ? null : (_) => _switchScope(true),
                  ),
                ],
              ),
            const SizedBox(height: 12),
            if (_loading)
              const Expanded(child: OrbitLoading('正在读取安排模板'))
            else ...[
              if (_suggestions.isNotEmpty) ...[
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: c.accentSoft,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: c.accent.withValues(alpha: 0.35)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '待审核的习惯沉淀建议（${_suggestions.length}）',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.accent),
                      ),
                      const SizedBox(height: 6),
                      for (final s in _suggestions)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(s.proposedText, style: const TextStyle(fontSize: 12.5)),
                                    if (s.reason.isNotEmpty)
                                      Text(s.reason, style: TextStyle(fontSize: 11, color: c.textSecondary)),
                                  ],
                                ),
                              ),
                              TextButton(
                                onPressed: _resolving ? null : () => _resolveSuggestion(s, 'dismiss'),
                                child: const Text('忽略'),
                              ),
                              FilledButton.tonal(
                                onPressed: _resolving ? null : () => _resolveSuggestion(s, 'accept'),
                                child: const Text('采纳写入'),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
              ],
              Expanded(
                child: TextField(
                  controller: _editor,
                  maxLines: null,
                  expands: true,
                  textAlignVertical: TextAlignVertical.top,
                  style: const TextStyle(fontSize: 13, height: 1.5),
                  decoration: const InputDecoration(
                    hintText: '例如：架构设计优先交给 Astra；前端交给 Sol，后端交给 Carbon；涉及数据库迁移增加独立审阅…',
                    alignLabelWithHint: true,
                  ),
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(fontSize: 12, color: c.danger)),
            ],
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('关闭')),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: (_saving || _loading || (_roomScope ? _roomHabits : _hostHabits) == null) ? null : _save,
                  icon: const Icon(Icons.save_rounded, size: 16),
                  label: Text(_saving ? '保存中…' : '保存习惯'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 打开「常用安排模板库」弹窗：浏览、从当前 Run 保存为模板、删除或一键选中套用。
Future<OrchestratorTemplate?> showOrchestratorTemplatesSheet(
  BuildContext context, {
  String? roomId,
  OrchestratorRun? saveFromRun,
}) {
  return showDialog<OrchestratorTemplate>(
    context: context,
    builder: (_) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680, maxHeight: 600),
        child: _TemplatesSheetBody(roomId: roomId, saveFromRun: saveFromRun),
      ),
    ),
  );
}

class _TemplatesSheetBody extends StatefulWidget {
  const _TemplatesSheetBody({this.roomId, this.saveFromRun});
  final String? roomId;
  final OrchestratorRun? saveFromRun;

  @override
  State<_TemplatesSheetBody> createState() => _TemplatesSheetBodyState();
}

class _TemplatesSheetBodyState extends State<_TemplatesSheetBody> {
  List<OrchestratorTemplate> _templates = const [];
  bool _loading = true;
  bool _mutating = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  Future<void> _load() async {
    if (!mounted) return;
    final app = AppScope.read(context);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await app.backend.listOrchestratorTemplates(roomId: widget.roomId);
      if (mounted) setState(() => _templates = list);
    } on Object catch (e) {
      if (mounted) _error = '$e';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _saveCurrentRun() async {
    final run = widget.saveFromRun;
    if (run == null || _mutating) return;
    final res = await showDialog<({String name, String desc})>(
      context: context,
      builder: (_) => _SaveTemplateDialog(initialName: run.title, initialDesc: run.plan?.goal ?? ''),
    );
    if (res == null || res.name.isEmpty || !mounted) return;
    setState(() {
      _mutating = true;
      _error = null;
    });
    try {
      await AppScope.read(context).backend.createOrchestratorTemplate(
            name: res.name,
            description: res.desc,
            sourceRunId: run.id,
            roomId: run.roomId,
            planSkeleton: run.plan?.toJson(),
          );
      if (!mounted) return;
      await _load();
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
  }

  Future<void> _delete(OrchestratorTemplate tpl) async {
    if (_mutating) return;
    setState(() {
      _mutating = true;
      _error = null;
    });
    try {
      await AppScope.read(context).backend.deleteOrchestratorTemplate(tpl.id, etag: tpl.etag);
      if (!mounted) return;
      await _load();
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: c.paneSolid,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: c.divider),
        ),
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.bookmarks_rounded, color: c.accent, size: 20),
                const SizedBox(width: 8),
                Text('常用安排模板库', style: context.textStyles.titleMedium),
                const Spacer(),
                if (widget.saveFromRun != null)
                  FilledButton.tonalIcon(
                    onPressed: _saveCurrentRun,
                    icon: const Icon(Icons.add_rounded, size: 16),
                    label: const Text('保存当前 Run 为模板'),
                  ),
                const SizedBox(width: 6),
                IconButton(onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close_rounded)),
              ],
            ),
            const SizedBox(height: 8),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_error!, style: TextStyle(fontSize: 12, color: c.danger)),
              ),
            Expanded(
              child: _loading
                  ? const OrbitLoading('正在读取分工习惯')
                  : _templates.isEmpty
                      ? const EmptyHint(
                          icon: Icons.bookmarks_outlined,
                          title: '暂无常用安排模板',
                          subtitle: '完成一次指挥运行后，可一键保存为模板，下次直接套用。',
                        )
                      : ListView.separated(
                          itemCount: _templates.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 8),
                          itemBuilder: (context, i) {
                            final tpl = _templates[i];
                            return Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: c.cardHigh,
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(color: c.paneBorder),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Flexible(
                                              child: Text(
                                                tpl.name,
                                                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Text(
                                              '已套用 ${tpl.useCount} 次',
                                              style: TextStyle(fontSize: 11, color: c.textTertiary),
                                            ),
                                          ],
                                        ),
                                        if (tpl.description.isNotEmpty) ...[
                                          const SizedBox(height: 4),
                                          Text(tpl.description, style: TextStyle(fontSize: 12, color: c.textSecondary)),
                                        ],
                                        if (tpl.tags.isNotEmpty) ...[
                                          const SizedBox(height: 6),
                                          Wrap(
                                            spacing: 6,
                                            children: [
                                              for (final tag in tpl.tags)
                                                Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: c.accentSoft,
                                                    borderRadius: BorderRadius.circular(99),
                                                  ),
                                                  child: Text(tag, style: TextStyle(fontSize: 10.5, color: c.accent)),
                                                ),
                                            ],
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: '删除模板',
                                    onPressed: _mutating ? null : () => _delete(tpl),
                                    icon: Icon(Icons.delete_outline_rounded, size: 18, color: c.textTertiary),
                                  ),
                                  const SizedBox(width: 4),
                                  FilledButton(
                                    onPressed: () => Navigator.of(context).pop(tpl),
                                    child: const Text('套用'),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SaveTemplateDialog extends StatefulWidget {
  const _SaveTemplateDialog({required this.initialName, required this.initialDesc});
  final String initialName;
  final String initialDesc;

  @override
  State<_SaveTemplateDialog> createState() => _SaveTemplateDialogState();
}

class _SaveTemplateDialogState extends State<_SaveTemplateDialog> {
  late final _nameCtrl = TextEditingController(text: widget.initialName);
  late final _descCtrl = TextEditingController(text: widget.initialDesc);

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('保存为常用安排模板'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(controller: _nameCtrl, decoration: const InputDecoration(labelText: '模板名称')),
            const SizedBox(height: 10),
            TextField(controller: _descCtrl, decoration: const InputDecoration(labelText: '适用场景说明')),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(context, (name: _nameCtrl.text.trim(), desc: _descCtrl.text.trim())),
            child: const Text('保存'),
          ),
        ],
      );
}
