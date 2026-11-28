import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/shared_clock.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';

/// F11 / B10：模型向用户发起的结构化提问卡（文本 / 密码 / 布尔 / 数字 / 单选选项 / 自定义其他项 / HTTPS URL 确认）。
class QuestionCard extends StatefulWidget {
  const QuestionCard({super.key, required this.question, this.dense = false, this.maxBodyHeight});
  final QuestionRequest question;
  final bool dense;
  final double? maxBodyHeight;

  @override
  State<QuestionCard> createState() => _QuestionCardState();
}

class _QuestionCardState extends State<QuestionCard> {
  final Map<String, TextEditingController> _textCtrls = {};
  final Map<String, String?> _selectedOption = {};
  final Map<String, bool> _otherActive = {};
  final Map<String, bool> _boolValues = {};
  bool _submitting = false;
  String? _error;
  bool _listeningClock = false;

  @override
  void initState() {
    super.initState();
    _initFields();
    if (widget.question.isPending && widget.question.autoResolutionMs != null) {
      SharedClock.instance.addListener(_onTick);
      _listeningClock = true;
    }
  }

  void _initFields() {
    for (final f in widget.question.questions) {
      _textCtrls.putIfAbsent(f.id, TextEditingController.new);
      if (f.options.isNotEmpty && !_selectedOption.containsKey(f.id)) {
        _selectedOption[f.id] = f.options.first.label;
      } else if (f.enumValues.isNotEmpty && !_selectedOption.containsKey(f.id)) {
        _selectedOption[f.id] = '${f.enumValues.first}';
      } else if (f.type == 'boolean' && !_boolValues.containsKey(f.id)) {
        _boolValues[f.id] = true;
      }
    }
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (_listeningClock) SharedClock.instance.removeListener(_onTick);
    for (final c in _textCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  String? _countdownLabel() {
    final ms = widget.question.autoResolutionMs;
    if (ms == null || !widget.question.isPending) return null;
    final deadline = widget.question.createdAt.add(Duration(milliseconds: ms));
    final remain = deadline.difference(DateTime.now()).inSeconds;
    if (remain <= 0) return '即将自动处理';
    final min = remain ~/ 60;
    final sec = remain % 60;
    return min > 0 ? '剩余 $min:${two(sec)}' : '剩余 ${sec}s';
  }

  Json _collectAnswers() {
    final out = <String, Object?>{};
    for (final f in widget.question.questions) {
      if (f.options.isNotEmpty) {
        if (_otherActive[f.id] == true) {
          final txt = _textCtrls[f.id]?.text.trim() ?? '';
          if (txt.isNotEmpty) out[f.id] = txt;
        } else if (_selectedOption[f.id] != null) {
          out[f.id] = _selectedOption[f.id];
        }
      } else if (f.enumValues.isNotEmpty) {
        if (_selectedOption[f.id] != null) out[f.id] = _selectedOption[f.id];
      } else if (f.type == 'boolean') {
        out[f.id] = _boolValues[f.id] ?? false;
      } else if (f.type == 'number' || f.type == 'integer') {
        final raw = _textCtrls[f.id]?.text.trim() ?? '';
        if (raw.isNotEmpty) {
          final parsed = f.type == 'integer' ? int.tryParse(raw) : num.tryParse(raw);
          out[f.id] = parsed ?? raw;
        }
      } else {
        final raw = _textCtrls[f.id]?.text.trim() ?? '';
        if (raw.isNotEmpty) out[f.id] = raw;
      }
    }
    return out;
  }

  Future<void> _submit({bool cancel = false}) async {
    if (_submitting) return;
    final answers = cancel ? null : _collectAnswers();
    if (!cancel) {
      for (final f in widget.question.questions) {
        if (f.required && !answers!.containsKey(f.id)) {
          setState(() => _error = '请先填写必填项：${f.header.isNotEmpty ? f.header : f.question}');
          return;
        }
      }
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await AppScope.read(context).answerQuestion(widget.question, answers: answers, cancel: cancel);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = '提交失败：$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final q = widget.question;
    final roomName = app.roomById(q.roomId)?.name ?? q.roomId;
    final countdown = _countdownLabel();

    return Container(
      padding: EdgeInsets.all(widget.dense ? 12 : 14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.info.withValues(alpha: 0.45)),
        boxShadow: [BoxShadow(color: c.info.withValues(alpha: 0.09), blurRadius: 20)],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              MemberAvatar(memberId: q.memberId, size: 30, ring: q.isPending),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${app.nameOf(q.memberId)} 向你提问确认',
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text),
                    ),
                    Text(
                      '$roomName · ${relativeLabel(q.createdAt)}',
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              if (countdown != null) ...[
                Tag(countdown, color: c.textSecondary, mono: true),
                const SizedBox(width: 6),
              ],
              Tag(
                q.isPending ? '待回答' : (q.state == 'cancelled' ? '已取消' : '已回答'),
                color: q.isPending ? c.info : c.success,
                filled: true,
                icon: q.isPending ? Icons.help_outline_rounded : Icons.check_circle_outline_rounded,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Builder(builder: (context) {
            final fieldsCol = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < q.questions.length; i++) ...[
                  if (i > 0) const SizedBox(height: 10),
                  _buildField(context, q.questions[i]),
                ],
              ],
            );
            if (widget.maxBodyHeight == null) return fieldsCol;
            return ConstrainedBox(
              constraints: BoxConstraints(maxHeight: widget.maxBodyHeight!),
              child: SingleChildScrollView(child: fieldsCol),
            );
          }),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: TextStyle(fontSize: 12, color: c.danger)),
          ],
          if (q.isPending) ...[
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: _submitting ? null : () => unawaited(_submit(cancel: true)),
                  child: const Text('跳过 / 取消'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _submitting ? null : () => unawaited(_submit()),
                  icon: _submitting
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8, color: Colors.white))
                      : const Icon(Icons.send_rounded, size: 15),
                  label: const Text('提交回答'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildField(BuildContext context, QuestionField f) {
    final c = context.colors;
    final ctrl = _textCtrls[f.id]!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            if (f.header.isNotEmpty) ...[
              Tag(f.header, color: c.accent, filled: true),
              const SizedBox(width: 6),
            ],
            Expanded(
              child: Text(
                '${f.question}${f.required ? ' *' : ''}',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: c.text, height: 1.4),
              ),
            ),
          ],
        ),
        if (f.url != null && f.url!.startsWith('https://')) ...[
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: c.warning.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.warning.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                Icon(Icons.link_rounded, size: 15, color: c.warning),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(f.url!, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 11.5, color: c.text)),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 7),
        if (f.options.isNotEmpty) ...[
          for (final opt in f.options)
            _OptionTile(
              label: opt.label,
              description: opt.description,
              selected: _otherActive[f.id] != true && _selectedOption[f.id] == opt.label,
              onTap: () => setState(() {
                _otherActive[f.id] = false;
                _selectedOption[f.id] = opt.label;
              }),
            ),
          if (f.isOther) ...[
            _OptionTile(
              label: '其他（自定义输入）',
              selected: _otherActive[f.id] == true,
              onTap: () => setState(() => _otherActive[f.id] = true),
            ),
            if (_otherActive[f.id] == true)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: _textBox(context, ctrl, hint: '输入你的自定义说明…', secret: f.isSecret),
              ),
          ],
        ] else if (f.enumValues.isNotEmpty)
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final v in f.enumValues)
                Pressable(
                  onTap: () => setState(() => _selectedOption[f.id] = '$v'),
                  pressScale: 0.95,
                  builder: (context, hi, _) {
                    final on = _selectedOption[f.id] == '$v';
                    return AnimatedContainer(
                      duration: Motion.fast,
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                      decoration: BoxDecoration(
                        color: on ? c.accent : (hi ? c.hover : c.codeBg),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text('$v', style: TextStyle(fontSize: 12.5, color: on ? Colors.white : c.text)),
                    );
                  },
                ),
            ],
          )
        else if (f.type == 'boolean')
          SizedBox(
            width: 160,
            child: SegmentedPill<bool>(
              values: const [true, false],
              selected: _boolValues[f.id] ?? true,
              label: (v) => v ? '是' : '否',
              height: 30,
              onChanged: (v) => setState(() => _boolValues[f.id] = v),
            ),
          )
        else
          _textBox(
            context,
            ctrl,
            hint: f.type == 'number' || f.type == 'integer' ? '输入数字（例如 8）' : '输入回答…',
            secret: f.isSecret,
            numeric: f.type == 'number' || f.type == 'integer',
          ),
      ],
    );
  }

  Widget _textBox(BuildContext context, TextEditingController ctrl, {required String hint, bool secret = false, bool numeric = false}) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.paneBorder),
      ),
      child: TextField(
        controller: ctrl,
        obscureText: secret,
        keyboardType: numeric ? TextInputType.number : TextInputType.text,
        style: TextStyle(fontSize: 13, color: c.text),
        decoration: InputDecoration(
          isDense: true,
          border: InputBorder.none,
          contentPadding: const EdgeInsets.symmetric(vertical: 9),
          hintText: hint,
          hintStyle: TextStyle(fontSize: 12.5, color: c.textTertiary),
        ),
      ),
    );
  }
}

class _OptionTile extends StatelessWidget {
  const _OptionTile({required this.label, this.description = '', required this.selected, required this.onTap});
  final String label;
  final String description;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.99,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        margin: const EdgeInsets.only(bottom: 5),
        padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
        decoration: BoxDecoration(
          color: selected ? c.accent.withValues(alpha: c.isDark ? 0.16 : 0.1) : (hi ? c.hover : c.codeBg),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: selected ? c.accent.withValues(alpha: 0.5) : c.divider),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                selected ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
                size: 16,
                color: selected ? c.accent : c.textTertiary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text)),
                  if (description.isNotEmpty)
                    Text(description, style: TextStyle(fontSize: 11.5, color: c.textTertiary, height: 1.35)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
