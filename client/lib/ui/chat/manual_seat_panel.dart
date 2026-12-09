import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import 'member_call_views.dart' show callIcon, callTone;
import '../widgets/segmented_pill.dart';
import '../widgets/user_action_card.dart';

/// 列表滚出视口时面板会被回收，粘贴的草稿按回合记在圆桌控制器上。
final _drafts = Expando<Map<String, String>>('manualSeatDrafts');

/// 成员卡里的占位：只有人工席位正在等这张卡片的回复时才展开转交面板。
class ManualSeatSlot extends StatelessWidget {
  const ManualSeatSlot({super.key, required this.room, required this.message});
  final RoomController room;
  final Message message;

  @override
  Widget build(BuildContext context) {
    final member = AppScope.of(context).member(message.authorId);
    if (member == null) return const SizedBox.shrink();
    final key = message.processRef?.turnKey ?? message.id;
    return ValueListenableBuilder<Member>(
      valueListenable: member,
      builder: (context, live, _) {
        final waiting = live.vendor == Vendor.manual &&
            live.status == MemberStatus.awaitingReply &&
            (live.turnKey == null || live.turnKey == key);
        if (!waiting) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(top: 10),
          child: ManualSeatPanel(room: room, message: message),
        );
      },
    );
  }
}

/// 人工席位正在等待时，成员卡里的转交面板。
///
/// ① 复制宿主整理好的完整 Markdown（交给它的内容 + 前文 + 回复要求）并交给任意外部助手；
/// ② 把回复粘贴回来；
/// ③ 确认去向：普通回合可点选交给谁；指挥者任务选择任务结果；讨论回合核对立场 / 质询 / 答辩 / 裁决。
/// 每次改动都用 dryRun 让宿主重新解析，提交时宿主再按同样的结果记录。
class ManualSeatPanel extends StatefulWidget {
  const ManualSeatPanel({super.key, required this.room, required this.message});
  final RoomController room;
  final Message message;

  @override
  State<ManualSeatPanel> createState() => _ManualSeatPanelState();
}

class _ManualSeatPanelState extends State<ManualSeatPanel> {
  late final TextEditingController _reply = TextEditingController(text: _draftStore[_turnKey] ?? '');

  String? _markdown;
  Future<String?>? _pending;
  bool _loading = false;
  String? _loadError;
  bool _copied = false;
  bool _showPackage = false;
  bool _hasReply = false;

  ManualReply? _preview;
  String? _previewError;
  Timer? _debounce;
  int _previewSeq = 0;

  /// 你在界面上改过的去向；为空时以回复里写的为准。
  List<String>? _handoffOverride;

  /// 你在界面上改过的交付方式（交流 / 质疑 / 求助）；为空时以回复里交付块写的为准。
  CallIntent? _intentOverride;

  ManualReportStatus? _statusOverride;
  bool _deliver = true;
  bool _submitting = false;
  bool _cancelling = false;
  String? _submitError;

  String get _turnKey => widget.message.processRef?.turnKey ?? widget.message.id;
  String get _memberId => widget.message.authorId;
  Map<String, String> get _draftStore => _drafts[widget.room] ??= <String, String>{};

  @override
  void initState() {
    super.initState();
    _hasReply = _reply.text.trim().isNotEmpty;
    _reply.addListener(_onReplyChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_load());
      if (_hasReply) _schedulePreview(immediate: true);
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _reply.removeListener(_onReplyChanged);
    _reply.dispose();
    super.dispose();
  }

  static String _errorText(Object e) => e is BackendException ? e.message : '$e';

  /// 同一时刻只拉一次；复制按钮在首次加载途中点下时等同一个结果。
  Future<String?> _load() {
    if (_markdown != null) return Future.value(_markdown);
    return _pending ??= _fetch().whenComplete(() => _pending = null);
  }

  Future<String?> _fetch() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final ctx = await widget.room.backend.turnContext(widget.room.roomId, _turnKey);
      if (!mounted) return null;
      setState(() => _markdown = ctx.text);
      return ctx.text;
    } on Object catch (e) {
      if (mounted) setState(() => _loadError = _errorText(e));
      return null;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _copy() async {
    final text = _markdown ?? await _load();
    if (text == null || !mounted) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copied = true);
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.trim().isEmpty || !mounted) return;
    if (text == _markdown) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('剪贴板里还是圆桌整理的输入，请先复制外部助手的回复')),
      );
      return;
    }
    _reply.text = text;
    _reply.selection = TextSelection.collapsed(offset: text.length);
  }

  void _onReplyChanged() {
    final text = _reply.text;
    final has = text.trim().isNotEmpty;
    if (has) {
      _draftStore[_turnKey] = text;
    } else {
      _draftStore.remove(_turnKey);
    }
    if (has != _hasReply) setState(() => _hasReply = has);
    _schedulePreview();
  }

  void _schedulePreview({bool immediate = false}) {
    _debounce?.cancel();
    _previewSeq++;
    final text = _reply.text;
    if (text.trim().isEmpty) {
      if (_preview != null || _previewError != null) {
        setState(() {
          _preview = null;
          _previewError = null;
        });
      }
      return;
    }
    _debounce = Timer(immediate ? Duration.zero : const Duration(milliseconds: 450), () => _runPreview(text));
  }

  Json? get _reportOverride => _statusOverride == null ? null : {'status': _statusOverride!.name};

  Future<void> _runPreview(String text) async {
    final seq = ++_previewSeq;
    try {
      final result = await widget.room.backend.submitManualReply(
        widget.room.roomId,
        _memberId,
        turnKey: _turnKey,
        body: text,
        dryRun: true,
        handoffTo: _handoffOverride,
        handoffIntent: _intentOverride,
        report: _reportOverride,
      );
      if (!mounted || seq != _previewSeq) return;
      setState(() {
        _preview = result;
        _previewError = null;
      });
    } on Object catch (e) {
      if (!mounted || seq != _previewSeq) return;
      setState(() {
        _preview = null;
        _previewError = _errorText(e);
      });
    }
  }

  void _toggleTarget(String id) {
    final current = List.of(_handoffOverride ?? _preview?.to ?? const <String>[]);
    current.contains(id) ? current.remove(id) : current.add(id);
    setState(() => _handoffOverride = current);
    _schedulePreview(immediate: true);
  }

  void _setStatus(ManualReportStatus status) {
    setState(() => _statusOverride = status);
    _schedulePreview(immediate: true);
  }

  void _setIntent(CallIntent intent) {
    setState(() => _intentOverride = intent);
    _schedulePreview(immediate: true);
  }

  Future<void> _submit() async {
    final text = _reply.text;
    if (text.trim().isEmpty || _submitting || _cancelling) return;
    _debounce?.cancel();
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    final messenger = ScaffoldMessenger.maybeOf(context);
    final drafts = _draftStore;
    final turnKey = _turnKey;
    try {
      final result = await widget.room.backend.submitManualReply(
        widget.room.roomId,
        _memberId,
        turnKey: _turnKey,
        body: text,
        deliver: _deliver,
        handoffTo: _handoffOverride,
        handoffIntent: _intentOverride,
        report: _reportOverride,
      );
      if (!result.accepted) {
        if (mounted) setState(() => _submitError = '主机尚未确认提交，请核对回复后重试。');
        return;
      }
      drafts.remove(turnKey);
      if (messenger?.mounted != true) return;
      // 宿主随后发布回复、结束回合；卡片不再处于等待状态时面板自动消失。
      if (result.problems.isNotEmpty) {
        messenger?.showSnackBar(SnackBar(content: Text('已提交。没有记录：${result.problems.join('；')}')));
      } else if (result.applied.isNotEmpty) {
        messenger?.showSnackBar(SnackBar(content: Text('已提交：${result.applied.join('、')}')));
      }
    } on Object catch (e) {
      if (mounted) setState(() => _submitError = _errorText(e));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _cancel() async {
    if (_cancelling) return;
    setState(() {
      _cancelling = true;
      _submitError = null;
    });
    final drafts = _draftStore;
    final turnKey = _turnKey;
    try {
      await AppScope.read(context).cancelTurn(_memberId, roomId: widget.room.roomId, turnKey: turnKey);
      drafts.remove(turnKey);
    } on Object catch (e) {
      if (mounted) setState(() => _submitError = _errorText(e));
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final p = _preview;
    final chars = _markdown?.length;
    final kind = p?.task != null ? '指挥者任务：${p!.task!.title}' : (p?.debate != null ? '圆桌讨论 · ${p!.debate!.phaseLabel}' : null);

    return UserActionCard(
      dense: true,
      tone: UserActionTone.warning,
      leading: MemberAvatar(memberId: _memberId, size: 28, ring: true),
      title: '等你把输入交给外部助手',
      subtitle: kind ?? '${app.nameOf(_memberId)}是人工席位：复制输入，问任意助手，再把回复贴回来',
      badgeLabel: '待你转交',
      badgeIcon: Icons.content_paste_go_rounded,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _StepLabel(n: 1, text: '复制完整输入，交给你常用的助手', done: _copied),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              UserActionButton(
                label: _copied ? '已复制，可再次复制' : '复制完整 Markdown',
                kind: _copied ? UserActionButtonKind.tonal : UserActionButtonKind.primary,
                icon: _copied ? Icons.check_rounded : Icons.content_copy_rounded,
                busy: _loading,
                onTap: _copy,
              ),
              UserActionButton(
                label: _showPackage ? '收起' : '预览',
                kind: UserActionButtonKind.subtle,
                icon: _showPackage ? Icons.expand_less_rounded : Icons.visibility_outlined,
                disabled: _markdown == null,
                onTap: () => setState(() => _showPackage = !_showPackage),
              ),
              if (chars != null)
                Text('$chars 字 · 约 ${(chars / 2).round()} tokens', style: TextStyle(fontSize: 11, color: c.textTertiary)),
            ],
          ),
          if (_loadError != null) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text('还拿不到整理好的输入：$_loadError', style: TextStyle(fontSize: 12, color: c.danger)),
                ),
                TextButton(onPressed: _load, child: const Text('重试')),
              ],
            ),
          ],
          if (_showPackage && _markdown != null) ...[
            const SizedBox(height: 8),
            Container(
              constraints: const BoxConstraints(maxHeight: 280),
              decoration: BoxDecoration(
                color: c.codeBg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.paneBorder),
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(10),
                child: SelectableText(
                  _markdown!,
                  style: TextStyle(fontSize: 11.5, height: 1.5, color: c.text, fontFamily: 'monospace'),
                ),
              ),
            ),
          ],
          const SizedBox(height: 12),
          _StepLabel(n: 2, text: '把回复完整粘贴回来', done: _hasReply),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: c.codeBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.paneBorder),
            ),
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.enter, control: true): _submit,
                const SingleActivator(LogicalKeyboardKey.enter, meta: true): _submit,
              },
              child: TextField(
                controller: _reply,
                minLines: 4,
                maxLines: 14,
                keyboardType: TextInputType.multiline,
                style: TextStyle(fontSize: 12.5, height: 1.45, color: c.text),
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                  hintText: '粘贴外部助手的完整回复（Markdown）。末尾的交付块、报告块和讨论块会被识别。',
                  hintStyle: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              UserActionButton(
                label: '从剪贴板粘贴',
                kind: UserActionButtonKind.subtle,
                icon: Icons.content_paste_rounded,
                onTap: _pasteFromClipboard,
              ),
              const Spacer(),
              Text('Ctrl+Enter 提交', style: TextStyle(fontSize: 11, color: c.textTertiary)),
            ],
          ),
          if (_hasReply) ...[
            const SizedBox(height: 10),
            _StepLabel(n: 3, text: '确认去向', done: false),
            const SizedBox(height: 6),
            if (_previewError != null)
              Text('解析失败：$_previewError', style: TextStyle(fontSize: 12, color: c.danger))
            else if (p == null)
              Text('正在解析…', style: TextStyle(fontSize: 12, color: c.textTertiary))
            else if (p.task != null)
              _TaskOutcome(
                report: p.report,
                selected: _statusOverride ?? p.report?.status ?? ManualReportStatus.done,
                onChanged: _setStatus,
              )
            else if (p.debate != null)
              _DebateOutcome(debate: p.debate!)
            else
              _HandoffOutcome(
                preview: p,
                memberId: _memberId,
                members: app.roomById(widget.room.roomId)?.memberIds ?? const [],
                selected: _handoffOverride ?? p.to,
                deliver: _deliver,
                intent: _intentOverride ?? p.intent,
                calls: app.capabilities.membersCalls,
                onToggle: _toggleTarget,
                onDeliverChanged: (v) => setState(() => _deliver = v),
                onIntent: _setIntent,
              ),
            if (p != null && p.problems.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final problem in p.problems)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Icon(Icons.warning_amber_rounded, size: 13, color: c.warning),
                      ),
                      const SizedBox(width: 5),
                      Expanded(child: Text(problem, style: TextStyle(fontSize: 12, height: 1.4, color: c.warning))),
                    ],
                  ),
                ),
            ],
          ],
        ],
      ),
      error: _submitError,
      actions: Wrap(
        spacing: 8,
        runSpacing: 6,
        alignment: WrapAlignment.end,
        children: [
          UserActionButton(
            label: '取消本轮',
            kind: UserActionButtonKind.subtle,
            busy: _cancelling,
            disabled: _submitting,
            onTap: _cancel,
          ),
          UserActionButton(
            label: _submitLabel,
            kind: UserActionButtonKind.primary,
            icon: Icons.send_rounded,
            busy: _submitting,
            disabled: !_hasReply || _cancelling,
            onTap: _submit,
          ),
        ],
      ),
    );
  }

  String get _submitLabel {
    final p = _preview;
    if (p == null) return '提交回复';
    if (p.task != null) return '提交给指挥者';
    if (p.debate != null) return '提交发言';
    final to = _handoffOverride ?? p.to;
    if (to.isEmpty || !_deliver || p.reason != null) return '提交回复';
    return switch (_intentOverride ?? p.intent) {
      CallIntent.challenge => '提交并质疑',
      CallIntent.ask => '提交并求助',
      CallIntent.talk => '提交并交付',
    };
  }
}

class _StepLabel extends StatelessWidget {
  const _StepLabel({required this.n, required this.text, required this.done});
  final int n;
  final String text;
  final bool done;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      children: [
        Container(
          width: 18,
          height: 18,
          alignment: Alignment.center,
          decoration: BoxDecoration(shape: BoxShape.circle, color: done ? c.success : c.hover),
          child: done
              ? const Icon(Icons.check_rounded, size: 12, color: Colors.white)
              : Text('$n', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.textSecondary)),
        ),
        const SizedBox(width: 7),
        Flexible(child: Text(text, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text))),
      ],
    );
  }
}

/// 普通回合：点成员头像决定交给谁（默认按回复里的交付块），可以只发布不交付。
class _HandoffOutcome extends StatelessWidget {
  const _HandoffOutcome({
    required this.preview,
    required this.memberId,
    required this.members,
    required this.selected,
    required this.deliver,
    required this.intent,
    required this.calls,
    required this.onToggle,
    required this.onDeliverChanged,
    required this.onIntent,
  });
  final ManualReply preview;
  final String memberId;
  final List<String> members;
  final List<String> selected;
  final bool deliver;

  /// 交付方式：交流 / 质疑 / 求助。
  final CallIntent intent;

  /// 主机支持成员互相点名（能选方式）。
  final bool calls;
  final ValueChanged<String> onToggle;
  final ValueChanged<bool> onDeliverChanged;
  final ValueChanged<CallIntent> onIntent;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final small = TextStyle(fontSize: 12, height: 1.45, color: c.textSecondary);
    final p = preview;
    final others = [for (final id in members) if (id != memberId) id];
    String names(List<String> ids) => ids.map(app.nameOf).join('、');
    final going = intent == CallIntent.talk ? '发布后交给 ${names(selected)}' : '发布后${intent.phrase(names(selected))}';
    final status = p.reason != null
        ? Text('不会交付：${p.reason}', style: small.copyWith(color: c.warning))
        : selected.isEmpty
            ? Text('只发布到圆桌，本轮结束。需要接着交给谁，点下面的头像。', style: small)
            : Row(
                children: [
                  Expanded(
                    child: Text(
                      deliver ? going : '只发布，不交给 ${names(selected)}',
                      style: small.copyWith(color: c.text, fontWeight: FontWeight.w500),
                    ),
                  ),
                  Switch.adaptive(value: deliver, onChanged: onDeliverChanged),
                ],
              );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        status,
        // 交给成员时可以选方式：质疑和求助时，对方的回复会交回这个席位（轮到时你再转交一次）。
        if (calls && p.reason == null && selected.isNotEmpty && deliver) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('方式', style: small),
              for (final option in CallIntent.values)
                Pressable(
                  key: ValueKey('manual-intent:${option.name}'),
                  onTap: () => onIntent(option),
                  pressScale: 0.95,
                  builder: (context, hi, _) => Tag(
                    option.label,
                    icon: callIcon(option),
                    color: option == intent ? callTone(c, option) : (hi ? c.text : c.textTertiary),
                    filled: option == intent,
                  ),
                ),
            ],
          ),
          if (intent != CallIntent.talk)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '${names(selected)} 的回复会交回${app.nameOf(memberId)}，轮到时请你再转交一次。',
                style: small.copyWith(color: c.textTertiary),
              ),
            ),
        ],
        if (p.reason == null && others.isNotEmpty) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final id in others)
                _TargetChip(
                  memberId: id,
                  selected: selected.contains(id),
                  hinted: p.suggested.contains(id),
                  onTap: () => onToggle(id),
                ),
            ],
          ),
        ],
        if (p.note.isNotEmpty && selected.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text('交付说明：${p.note}', maxLines: 3, overflow: TextOverflow.ellipsis, style: small),
        ],
        if (p.unknown.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text('不在本桌、已忽略：${p.unknown.join('、')}', style: small.copyWith(color: c.danger)),
        ],
        if (p.suggested.isNotEmpty && selected.isEmpty) ...[
          const SizedBox(height: 4),
          Text('正文提到了 ${names(p.suggested)}，点头像即可交给 TA。', style: small.copyWith(color: c.textTertiary)),
        ],
      ],
    );
  }
}

class _TargetChip extends StatelessWidget {
  const _TargetChip({required this.memberId, required this.selected, required this.hinted, required this.onTap});
  final String memberId;
  final bool selected;
  final bool hinted;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: selected ? '不交给 ${app.nameOf(memberId)}' : '交给 ${app.nameOf(memberId)}',
      builder: (context, hi, _) => Container(
        padding: const EdgeInsets.fromLTRB(3, 3, 10, 3),
        decoration: BoxDecoration(
          color: selected ? c.accent.withValues(alpha: 0.14) : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: selected ? c.accent : (hinted ? c.accent.withValues(alpha: 0.4) : c.paneBorder),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            MemberAvatar(memberId: memberId, size: 20),
            const SizedBox(width: 6),
            Text(
              app.nameOf(memberId),
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: selected ? c.accent : c.text),
            ),
            if (selected) ...[
              const SizedBox(width: 4),
              Icon(Icons.check_rounded, size: 13, color: c.accent),
            ],
          ],
        ),
      ),
    );
  }
}

/// 指挥者派的任务：选择任务结果（默认按回复里的报告块，没写时按完成）。
class _TaskOutcome extends StatelessWidget {
  const _TaskOutcome({required this.report, required this.selected, required this.onChanged});
  final ManualReport? report;
  final ManualReportStatus selected;
  final ValueChanged<ManualReportStatus> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final small = TextStyle(fontSize: 12, height: 1.45, color: c.textSecondary);
    final r = report;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('结果交给指挥者，由它安排下一步。任务结果：', style: small),
        const SizedBox(height: 6),
        Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 300),
            child: SegmentedPill<ManualReportStatus>(
              values: ManualReportStatus.values,
              selected: selected,
              label: (s) => s.label,
              onChanged: onChanged,
              height: 28,
            ),
          ),
        ),
        if (r != null && r.summary.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text('结论：${r.summary}', maxLines: 3, overflow: TextOverflow.ellipsis, style: small.copyWith(color: c.text)),
        ],
        if (r != null && (r.risks.isNotEmpty || r.needs.isNotEmpty)) ...[
          const SizedBox(height: 2),
          Text(
            [
              if (r.risks.isNotEmpty) '风险：${r.risks.join('；')}',
              if (r.needs.isNotEmpty) '需要：${r.needs.join('；')}',
            ].join('  ·  '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: small,
          ),
        ],
        if (r != null && r.source == 'default')
          Text('回复里没有报告块：结论取正文第一段。', style: small.copyWith(color: c.textTertiary)),
      ],
    );
  }
}

/// 讨论回合：逐条核对回复里的立场 / 质询 / 答辩 / 裁决块。
class _DebateOutcome extends StatelessWidget {
  const _DebateOutcome({required this.debate});
  final ManualDebate debate;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final small = TextStyle(fontSize: 12, height: 1.45, color: c.textSecondary);
    if (debate.items.isEmpty) {
      return Text(
        debate.phase == 'position' || debate.phase == 'verdict'
            ? '回复里没有${debate.phaseLabel}块：宿主会取正文开头作为${debate.phase == 'position' ? '立场' : '裁决'}。'
            : '回复里没有${debate.phaseLabel}块：这次发言只作为正文发布，不进争点台账。',
        style: small,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('将记录到讨论台账（${debate.phaseLabel}阶段）：', style: small),
        for (final item in debate.items)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    item.ok ? Icons.check_circle_outline_rounded : Icons.remove_circle_outline_rounded,
                    size: 14,
                    color: item.ok ? c.success : c.textTertiary,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    item.text,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: small.copyWith(
                      color: item.ok ? c.text : c.textTertiary,
                      decoration: item.ok ? null : TextDecoration.lineThrough,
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
