import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/flow_loading.dart';
import 'sheet.dart';

/// F19 / B28：圆桌长期记忆编辑器（ETag 并发保护）+ 书记员记忆修订提案审批。
Future<void> showRoomMemorySheet(BuildContext context, RoomController room) => showAdaptiveSheet<void>(
      context,
      maxWidth: 740,
      builder: (_) => _RoomMemoryBody(room: room),
    );

class _RoomMemoryBody extends StatefulWidget {
  const _RoomMemoryBody({required this.room});
  final RoomController room;

  @override
  State<_RoomMemoryBody> createState() => _RoomMemoryBodyState();
}

class _RoomMemoryBodyState extends State<_RoomMemoryBody> {
  final _ctrl = TextEditingController();
  RoomMemory? _memory;
  List<MemoryProposal> _proposals = const [];
  bool _loading = true;
  bool _saving = false;
  String? _error;
  String? _notice;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    final app = AppScope.read(context);
    try {
      final results = await Future.wait([
        app.backend.getRoomMemory(widget.room.roomId),
        app.backend.listMemoryProposals(widget.room.roomId),
      ]);
      if (!mounted) return;
      final mem = results[0] as RoomMemory;
      final props = results[1] as List<MemoryProposal>;
      _memory = mem;
      _proposals = props;
      _ctrl.text = mem.markdown;
    } on Object catch (e) {
      if (mounted) _error = '$e';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    final mem = _memory;
    if (mem == null || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
      _notice = null;
    });
    final app = AppScope.read(context);
    try {
      final saved = await app.backend.putRoomMemory(
        widget.room.roomId,
        markdown: _ctrl.text,
        etag: mem.etag,
      );
      if (!mounted) return;
      setState(() {
        _memory = saved;
        _notice = '已保存（v${saved.revision}），后续回合提示词与 MEMORY.md 将自动同步';
      });
    } on BackendException catch (e) {
      if (mounted) {
        setState(() => _error = e.conflict ? '记忆已被其他设备修改（412），请先刷新合并后再保存。' : e.message);
      }
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  bool _resolving = false;

  Future<void> _resolveProposal(MemoryProposal p, String decision) async {
    if (_resolving) return;
    final app = AppScope.read(context);
    setState(() {
      _resolving = true;
      _error = null;
    });
    try {
      await app.resolveMemoryProposal(widget.room.roomId, p.id, decision: decision);
      if (mounted) await _load();
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _resolving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final pending = _proposals.where((p) => p.isPending).toList();
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 650),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 10),
            child: Row(
              children: [
                Icon(Icons.auto_stories_outlined, size: 20, color: c.accent),
                const SizedBox(width: 10),
                Text('圆桌长期记忆（MEMORY.md）', style: context.textStyles.titleMedium),
                const SizedBox(width: 8),
                if (_memory != null) Tag('v${_memory!.revision}', mono: true),
                const Spacer(),
                IconAction(icon: Icons.refresh_rounded, tooltip: '刷新最新记忆', onTap: _loading ? null : _load),
                IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
              ],
            ),
          ),
          Divider(height: 1, color: c.divider),
          Flexible(
            child: _loading
                ? const Padding(
                    padding: EdgeInsets.all(40),
                    child: FlowLoading('正在读取圆桌记忆'),
                  )
                : SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (pending.isNotEmpty) ...[
                          SectionLabel('待批准的书记员记忆提案（${pending.length}）'),
                          for (final p in pending)
                            Container(
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.all(11),
                              decoration: BoxDecoration(
                                color: c.card,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: c.info.withValues(alpha: 0.4)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(p.title, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                                      ),
                                      if (p.createdAt != null)
                                        Text(relativeLabel(p.createdAt!), style: TextStyle(fontSize: 11, color: c.textTertiary)),
                                    ],
                                  ),
                                  if (p.summary.isNotEmpty) ...[
                                    const SizedBox(height: 3),
                                    Text(p.summary, style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
                                  ],
                                  if (p.diff.isNotEmpty) ...[
                                    const SizedBox(height: 6),
                                    Container(
                                      padding: const EdgeInsets.all(8),
                                      decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(8)),
                                      child: SelectableText(p.diff, style: monoStyle(context, size: 11.5)),
                                    ),
                                  ],
                                  const SizedBox(height: 8),
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.end,
                                    children: [
                                      TextButton(
                                        onPressed: _resolving ? null : () => _resolveProposal(p, 'reject'),
                                        style: TextButton.styleFrom(foregroundColor: c.danger),
                                        child: const Text('拒绝'),
                                      ),
                                      const SizedBox(width: 6),
                                      FilledButton(
                                        onPressed: _resolving ? null : () => _resolveProposal(p, 'approve'),
                                        child: const Text('批准合并'),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          const SizedBox(height: 6),
                        ],
                        const SectionLabel('Markdown 正文'),
                        TextField(
                          controller: _ctrl,
                          minLines: 10,
                          maxLines: 18,
                          style: monoStyle(context, size: 12.5, color: c.text),
                          decoration: InputDecoration(
                            hintText: '# 圆桌长期记忆\n\n记录经本桌确认的架构决定、边界约束与术语约定…',
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                        ),
                        if (_error != null) ...[
                          const SizedBox(height: 8),
                          Text(_error!, style: TextStyle(fontSize: 12, color: c.danger)),
                        ],
                        if (_notice != null) ...[
                          const SizedBox(height: 8),
                          Text(_notice!, style: TextStyle(fontSize: 12, color: c.success)),
                        ],
                      ],
                    ),
                  ),
          ),
          Divider(height: 1, color: c.divider),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
            child: Row(
              children: [
                Text(
                  _memory?.etag.isNotEmpty == true ? 'If-Match: ${_memory!.etag}' : 'ETag 并发保护',
                  style: monoStyle(context, size: 11, color: c.textTertiary),
                ),
                const Spacer(),
                TextButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('关闭')),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _loading || _saving || _memory == null ? null : _save,
                  icon: _saving
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8, color: Colors.white))
                      : const Icon(Icons.save_outlined, size: 16),
                  label: const Text('保存记忆'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
