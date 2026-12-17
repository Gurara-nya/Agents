import 'dart:async';
import 'dart:io' show File;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../core/file_links.dart';
import '../../core/browser_support.dart';
import '../../core/format.dart';
import '../../core/platform.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/autocomplete_models.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../data/remote_backend.dart';
import '../../state/app_controller.dart';
import '../../state/composer_draft.dart';
import '../../state/autocomplete_controller.dart';
import '../../state/room_controller.dart';
import '../orchestrator/orchestrator_sheets.dart';
import '../sheets/file_preview_sheet.dart';
import '../sheets/settings_sheet.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';
import 'ghost_text_controller.dart';
import 'message_actions.dart';
import 'path_completion.dart';
import '../widgets/toast.dart';
import '../widgets/fit_text.dart';
import '../widgets/orbit_loading.dart';
import 'token_capsule.dart';
import 'ultra_rim.dart';

final _mentionPattern = RegExp(r'@([\w一-龥]*)$');

/// 供指挥台向全应用唯一的 Composer 请求预填文案或发起新 Run 的轻量信号。
class ComposerIntent {
  const ComposerIntent({this.prefillText, this.startNewRun = false, this.focus = true});
  final String? prefillText;
  final bool startNewRun;
  final bool focus;
}

/// 输入区：选择发言方式（对话 / 指挥 / 讨论等）、收件人、引用、@ 提及与指挥运行快捷条。
class Composer extends StatefulWidget {
  const Composer({
    super.key,
    required this.room,
    required this.compact,
    this.header,
    this.inOrchestrator = false,
    this.intentNotifier,
  });

  final RoomController room;
  final bool compact;

  /// 嵌在输入区顶部的状态行（接力进度 / 待回答提问）。
  final Widget? header;

  /// 是否正在指挥台视图底部渲染（自动切至指挥模式，并在 Run 快捷条右侧提供暂停/继续/停止）。
  final bool inOrchestrator;

  /// 外部意图通知（如在安排卡点击「说要改什么」或在多 Run 时点击「+」）。
  final ValueNotifier<ComposerIntent?>? intentNotifier;

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> with TickerProviderStateMixin {
  final _text = GhostTextEditingController();
  final _focus = FocusNode();
  final _doneWhen = TextEditingController();
  late final AnimationController _ghostFade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  );
  late final AnimationController _acceptFlash = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 360),
  );
  int _flashStart = 0;
  int _flashEnd = 0;
  String _lastRenderedGhost = '';
  AppController? _app;

  SendMode _mode = SendMode.direct;
  SendMode _chatSubMode = SendMode.direct;
  bool _modeInitialized = false;
  WorktreeMode _orchWorktreeMode = WorktreeMode.auto;
  bool _orchObserveOnly = false;
  bool _orchAutoStart = false;
  String? _orchTemplateId;
  String? _orchTemplateName;
  String? _orchTargetRunId;
  bool _orchForceNewRun = false;
  bool _orchControlBusy = false;
  String? _runLimitNotice;
  String? _runLimitActiveRunId;
  final List<String> _to = [];
  int _limit = 8;

  /// 讨论协议参数（宿主支持 discussion.debate 时，讨论模式改为立论 → 质询 → 答辩 → 裁决）。
  DebateOptions _debate = const DebateOptions();
  String? _mention;
  bool _hadText = false;

  /// 光标前的路径片段补全（`src/sy`、`./docs/`、`@retry`）。
  final _paths = PathCompletionController();

  /// 草稿被清空（发出或删光）、换圆桌时递增，输入框据此回到自然高度。
  int _draftEpoch = 0;
  bool get _sending => widget.room.draft.sending;
  bool _stopping = false;
  ({String member, String turn})? _steer;
  ({String turn, String text, String id})? _pendingSteer;
  bool _suppressDraftTrigger = false;
  TextEditingValue _lastEdit = TextEditingValue.empty;
  List<DraftAttachment> get _attachments => widget.room.draft.attachments;
  final List<_DraftBoardItem> _boardItems = [
    _DraftBoardItem(id: 'item-1', title: TextEditingController(), paths: TextEditingController(), acceptance: TextEditingController()),
  ];
  int _nextBoardItem = 2;
  String _boardDraftId = newId('board');

  static const int _maxAttachments = 16;
  static const int _maxAttachmentBytes = 25 * 1024 * 1024;

  bool get _mobile => isPhone;
  List<String> get _readyAttachmentIds => [
        for (final a in _attachments)
          if (a.attachmentId != null) a.attachmentId!,
      ];

  @override
  void initState() {
    super.initState();
    _attachDraft();
    widget.room.replyTo.addListener(_onReply);
    widget.intentNotifier?.addListener(_onIntent);
    _ghostFade.addListener(_paintGhostOverlay);
    _acceptFlash.addListener(_paintAcceptFlash);
    _paths.addListener(_onPathsChanged);
  }

  void _attachDraft() {
    final draft = widget.room.draft;
    _lastEdit = draft.edit.copyWith(composing: TextRange.empty);
    _text.value = _lastEdit;
    _hadText = _lastEdit.text.trim().isNotEmpty;
    _mention = null;
    _text.addListener(_onText);
    draft.addListener(_onDraftChanged);
  }

  void _onDraftChanged() {
    if (!mounted) return;
    final saved = widget.room.draft.edit;
    if (_text.text != saved.text) {
      _suppressDraftTrigger = true;
      _text.value = saved;
      _suppressDraftTrigger = false;
    }
    setState(() {});
  }

  bool _pathsShown = false;

  /// 在光标处插入外部请求的文字（例如快速打开里选中的文件路径），前后自动补空格。
  void _onInsertRequest() {
    final app = _app;
    final insert = app?.composerInsert.value;
    if (!mounted || app == null || insert == null || insert.isEmpty) return;
    app.composerInsert.value = null;
    final value = _text.value;
    final sel = value.selection;
    final start = sel.isValid ? sel.start.clamp(0, value.text.length) : value.text.length;
    final end = sel.isValid ? sel.end.clamp(start, value.text.length) : value.text.length;
    final before = value.text.substring(0, start);
    final after = value.text.substring(end);
    final lead = before.isEmpty || RegExp(r'\s$').hasMatch(before) ? '' : ' ';
    final trail = after.startsWith(' ') || after.startsWith('\n') ? '' : ' ';
    final text = '$before$lead$insert$trail$after';
    final cursor = before.length + lead.length + insert.length + trail.length;
    _text.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: cursor));
    _paths.dismiss();
    _focus.requestFocus();
  }

  void _onPathsChanged() {
    if (!mounted) return;
    if (_paths.visible != _pathsShown) {
      _pathsShown = _paths.visible;
      if (_pathsShown) _app?.autocomplete.clearSuggestion();
    }
    setState(() {});
  }

  String? get _projectId => _app?.roomById(widget.room.roomId)?.projectId;

  void _updatePathToken() {
    final app = _app;
    if (app == null) return;
    final value = _text.value;
    final sel = value.selection;
    final composing = value.isComposingRangeValid && !value.composing.isCollapsed;
    final cursor = sel.isValid && sel.isCollapsed ? sel.baseOffset : -1;
    final token = composing || cursor < 0
        ? null
        : pathTokenAt(value.text, cursor, allowFuzzy: _suggestions().isEmpty);
    _paths.update(app, _projectId, token);
  }

  void _pickPath(DirEntry entry) {
    final token = _paths.token;
    if (token == null) return;
    final next = applyPathCompletion(_text.text, token, entry);
    _text.value = TextEditingValue(text: next.text, selection: TextSelection.collapsed(offset: next.cursor));
    if (!entry.isDirectory) _paths.dismiss();
    _focus.requestFocus();
  }

  @override
  void didUpdateWidget(covariant Composer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.intentNotifier != widget.intentNotifier) {
      oldWidget.intentNotifier?.removeListener(_onIntent);
      widget.intentNotifier?.addListener(_onIntent);
    }
    if (oldWidget.room != widget.room) {
      oldWidget.room.replyTo.removeListener(_onReply);
      widget.room.replyTo.addListener(_onReply);
      final app = _app;
      _orchTargetRunId = null;
      _orchForceNewRun = false;
      _runLimitNotice = null;
      _runLimitActiveRunId = null;
      oldWidget.room.draft.removeListener(_onDraftChanged);
      _text.removeListener(_onText);
      _attachDraft();
      _stopping = false;
      _steer = null;
      _pendingSteer = null;
      _draftEpoch++;
      final members = _members;
      if (app != null) {
        final saved = widget.inOrchestrator && app.showOrchestrator
            ? SendMode.orchestrate
            : app.sendModeForRoom(widget.room.roomId);
        _mode = saved;
        if (saved.isChatMode) _chatSubMode = saved;
      }
      _restoreRecipients(members);
    } else if (!oldWidget.inOrchestrator && widget.inOrchestrator) {
      final app = _app;
      if (app != null && app.showOrchestrator) {
        _mode = SendMode.orchestrate;
        app.rememberRoomSendMode(widget.room.roomId, SendMode.orchestrate);
      }
    }
  }

  void _onIntent() {
    final intent = widget.intentNotifier?.value;
    if (intent == null || !mounted || _app?.showOrchestrator != true) return;
    widget.intentNotifier?.value = null;
    setState(() {
      _mode = SendMode.orchestrate;
      _app?.rememberRoomSendMode(widget.room.roomId, SendMode.orchestrate);
      if (intent.startNewRun) {
        _orchForceNewRun = true;
        _orchTargetRunId = null;
      } else {
        _orchForceNewRun = false;
      }
      if (intent.prefillText != null) {
        _text.text = intent.prefillText!;
        _text.selection = TextSelection.collapsed(offset: _text.text.length);
      }
    });
    if (intent.focus) _focus.requestFocus();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.read(context);
    if (!identical(app, _app)) {
      _app?.autocomplete.removeListener(_onAutocompleteChanged);
      _app?.composerInsert.removeListener(_onInsertRequest);
      _app = app;
      app.autocomplete.addListener(_onAutocompleteChanged);
      app.composerInsert.addListener(_onInsertRequest);
      if (app.composerInsert.value != null) scheduleMicrotask(_onInsertRequest);
    }
    if (!_modeInitialized) {
      _modeInitialized = true;
      final hasOrch = app.showOrchestrator;
      if (widget.inOrchestrator && hasOrch) {
        _mode = SendMode.orchestrate;
      } else {
        final saved = app.sendModeForRoom(widget.room.roomId);
        final legacyHidden = !app.settings.showLegacySendModes &&
            (saved == SendMode.relay || saved == SendMode.board);
        _mode = (saved == SendMode.orchestrate && !hasOrch) || legacyHidden ? SendMode.direct : saved;
        if (_mode.isChatMode) _chatSubMode = _mode;
      }
      _restoreRecipients(_members);
    }
    _paintGhostOverlay();
  }

  @override
  void dispose() {
    final autocomplete = _app?.autocomplete;
    autocomplete?.removeListener(_onAutocompleteChanged);
    _app?.composerInsert.removeListener(_onInsertRequest);
    // 切换圆桌时新旧输入框在同一帧交替：旧输入框在元素树锁定（finalizeTree）期间销毁，
    // 此时同步清空会通知新输入框重建而触发断言，因此推迟到本帧结束后再清空。
    if (autocomplete != null) scheduleMicrotask(autocomplete.clearSuggestion);
    widget.room.replyTo.removeListener(_onReply);
    widget.room.draft.removeListener(_onDraftChanged);
    widget.intentNotifier?.removeListener(_onIntent);
    _paths
      ..removeListener(_onPathsChanged)
      ..dispose();
    _ghostFade.dispose();
    _acceptFlash.dispose();
    _text.dispose();
    _doneWhen.dispose();
    for (final bi in _boardItems) {
      bi.dispose();
    }
    _focus.dispose();
    super.dispose();
  }

  bool get _animateAutocomplete {
    final app = _app;
    if (app == null) return false;
    return app.settings.autocompleteAnimations && !app.settings.reduceMotion;
  }

  void _onAutocompleteChanged() {
    if (!mounted) return;
    final nextGhost = _app?.autocomplete.suggestion ?? '';
    if (nextGhost != _lastRenderedGhost) {
      _lastRenderedGhost = nextGhost;
      if (nextGhost.isEmpty) {
        _ghostFade.value = 0;
        _text.clearGhost();
      } else if (_animateAutocomplete) {
        _ghostFade.forward(from: 0);
      } else {
        _ghostFade.value = 1;
        _paintGhostOverlay();
      }
    }
  }

  void _paintGhostOverlay() {
    if (!mounted) return;
    final c = context.colors;
    final ghost = _app?.autocomplete.suggestion ?? '';
    if (ghost.isEmpty) {
      _text.clearGhost();
      return;
    }
    final opacity = Curves.easeOutCubic.transform(_ghostFade.value);
    _text.setGhost(
      text: ghost,
      opacity: opacity,
      color: c.textTertiary.withValues(alpha: c.isDark ? 0.72 : 0.65),
    );
  }

  void _paintAcceptFlash() {
    if (!mounted) return;
    final c = context.colors;
    final strength = 1.0 - Curves.easeOutCubic.transform(_acceptFlash.value);
    _text.setAcceptFlash(
      start: _flashStart,
      end: _flashEnd,
      strength: strength,
      color: c.accent.withValues(alpha: c.isDark ? 0.28 : 0.18),
    );
  }

  void _triggerAcceptFlash(int start, int end) {
    if (!_animateAutocomplete || end <= start) return;
    _flashStart = start;
    _flashEnd = end;
    _acceptFlash.forward(from: 0);
  }

  void _schedulePredict({bool force = false}) {
    final app = _app;
    if (app == null) return;
    final value = _text.value;
    final sel = value.selection;
    final cursor = sel.baseOffset < 0 ? value.text.length : sel.baseOffset.clamp(0, value.text.length);
    final caretAtEnd = !sel.isValid || (sel.isCollapsed && cursor == value.text.length);
    final composing = value.isComposingRangeValid && !value.composing.isCollapsed;
    app.autocomplete.onDraftChanged(
      roomId: widget.room.roomId,
      prefix: value.text.substring(0, cursor),
      suffix: value.text.substring(cursor),
      mode: _mode,
      recipients: _mode == SendMode.group ? const [] : List.of(_to),
      replyToId: widget.room.replyTo.value?.id,
      composing: composing,
      caretAtEnd: caretAtEnd,
      mentionOpen: _suggestions().isNotEmpty || _paths.visible,
      force: force,
    );
  }

  List<String> get _members => AppScope.read(context).roomById(widget.room.roomId)?.memberIds ?? const [];

  bool _debating(AppController app) =>
      _mode == SendMode.discuss && (app.capabilities.discussionDebate || app.isDemo);

  /// 主持人选“自动”时宿主的选择：第一位没参与讨论的成员，没有则第一位参与者。
  String? _autoModerator(List<String> members) =>
      members.where((m) => !_to.contains(m)).firstOrNull ?? _to.firstOrNull;

  String _moderatorName(AppController app, List<String> members) => switch (_debate.moderator) {
        DebateOptions.autoModerator => _autoModerator(members) == null ? '自动' : app.nameOf(_autoModerator(members)!),
        DebateOptions.userModerator => '你',
        final id => app.nameOf(id),
      };

  void _onReply() {
    final reply = widget.room.replyTo.value;
    if (reply == null) return;
    if (_steer != null) setState(() => _steer = null);
    // 回复某位成员时，默认点名这位成员。
    if (!reply.isUser && !reply.isEvent && _members.contains(reply.authorId)) {
      setState(() {
        if (_mode == SendMode.group || _mode == SendMode.direct) {
          _mode = SendMode.direct;
          _to
            ..clear()
            ..add(reply.authorId);
          _rememberChatRecipients();
        }
      });
    }
    _focus.requestFocus();
  }

  void _onText() {
    final value = _text.value;
    // Ghost and acceptance animations repaint this controller without editing the draft.
    if (value == _lastEdit) return;
    _lastEdit = value;
    widget.room.draft.edit = value;
    final cursor = value.selection.baseOffset < 0 ? value.text.length : value.selection.baseOffset;
    final before = value.text.substring(0, cursor.clamp(0, value.text.length));
    final q = _mentionPattern.firstMatch(before)?.group(1);
    final hasText = value.text.trim().isNotEmpty;
    if (q != _mention || hasText != _hadText) {
      setState(() {
        _mention = q;
        if (_hadText && !hasText) _draftEpoch++;
        _hadText = hasText;
      });
    }
    _updatePathToken();
    if (!_suppressDraftTrigger) {
      _schedulePredict();
    }
  }

  void _acceptGhostAll() {
    final ac = _app?.autocomplete;
    if (ac == null || !ac.hasSuggestion) return;
    final insertion = ac.acceptAll(widget.room.roomId);
    if (insertion.isEmpty) return;
    final start = _text.text.length;
    final nextText = _text.text + insertion;
    _suppressDraftTrigger = true;
    _text.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextText.length),
    );
    _suppressDraftTrigger = false;
    _triggerAcceptFlash(start, nextText.length);
    if (ac.settings.autoTriggerAfterAccept) {
      _schedulePredict();
    }
    _focus.requestFocus();
  }

  void _acceptGhostWord() {
    final ac = _app?.autocomplete;
    if (ac == null || !ac.hasSuggestion) return;
    final start = _text.text.length;
    final chunk = ac.acceptWord(widget.room.roomId, _text.text);
    if (chunk.isEmpty) return;
    final nextText = _text.text + chunk;
    _suppressDraftTrigger = true;
    _text.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextText.length),
    );
    _suppressDraftTrigger = false;
    _triggerAcceptFlash(start, nextText.length);
    if (!ac.hasSuggestion && ac.settings.autoTriggerAfterAccept) {
      _schedulePredict();
    }
    _focus.requestFocus();
  }

  List<String> _suggestions() {
    final q = _mention;
    if (q == null) return const [];
    final app = AppScope.read(context);
    return _members.where((id) => app.nameOf(id).toLowerCase().startsWith(q.toLowerCase())).toList();
  }

  void _pickMention(String id) {
    final app = AppScope.read(context);
    final value = _text.value;
    final cursor = value.selection.baseOffset < 0 ? value.text.length : value.selection.baseOffset;
    final before = value.text.substring(0, cursor);
    final after = value.text.substring(cursor);
    final m = _mentionPattern.firstMatch(before);
    if (m == null) return;
    final head = '${before.substring(0, m.start)}@${app.nameOf(id)} ';
    _text.value = TextEditingValue(text: head + after, selection: TextSelection.collapsed(offset: head.length));
    setState(() {
      _mention = null;
      switch (_mode) {
        case SendMode.orchestrate:
          break;
        case SendMode.group || SendMode.direct || SendMode.fanout:
          if (!_to.contains(id)) _to.add(id);
          _mode = _chatModeFor(_to.length);
          _chatSubMode = _mode;
        case SendMode.discuss || SendMode.relay || SendMode.board:
          if (!_to.contains(id)) _to.add(id);
      }
    });
    _rememberChatRecipients();
    _focus.requestFocus();
  }

  void _restoreRecipients(List<String> members) {
    final app = _app;
    final remembered = app?.settings.chatRecipients(app.composerPrefsKey(widget.room.roomId));
    _to.clear();
    if (_mode.isChatMode && remembered != null) {
      _to.addAll(remembered.where(members.contains));
    } else if (_mode != SendMode.group && members.isNotEmpty) {
      _to.add(members.first);
    }
    _syncRecipientsWithRoom(members);
  }

  void _rememberChatRecipients() {
    _steer = null;
    final app = _app;
    if (app != null && _mode.isChatMode) {
      app.settings.rememberChatRecipients(app.composerPrefsKey(widget.room.roomId), _to);
    }
  }

  /// 对话模式下由选中的成员决定发送方式：一位都不选 = 只发到群里；一位 = 请 TA 回答；多位 = 各自回答。
  static SendMode _chatModeFor(int selected) =>
      selected == 0 ? SendMode.group : (selected == 1 ? SendMode.direct : SendMode.fanout);

  void _toggle(String id) {
    setState(() {
      switch (_mode) {
        case SendMode.orchestrate:
          break;
        case SendMode.group || SendMode.direct || SendMode.fanout:
          if (!_to.remove(id)) _to.add(id);
          _mode = _chatModeFor(_to.length);
          _chatSubMode = _mode;
        case SendMode.discuss || SendMode.relay || SendMode.board:
          if (_to.contains(id)) {
            if (_to.length > 1) _to.remove(id);
          } else {
            _to.add(id);
          }
      }
    });
    _rememberChatRecipients();
  }

  void _setMode(SendMode m) {
    if (m.isOrchestrate && _app?.showOrchestrator != true) return;
    final restore = !_mode.isChatMode && m.isChatMode;
    setState(() {
      _mode = m;
      _runLimitNotice = null;
      if (m.isChatMode) _chatSubMode = m;
      if (m == SendMode.discuss && _limit > 6) _limit = 4;
      final members = _members;
      if (restore) {
        _restoreRecipients(members);
        return;
      }
      if (m == SendMode.group) _to.clear();
      if (m == SendMode.direct && _to.length > 1) _to.removeRange(1, _to.length);
      if (m != SendMode.group && m != SendMode.orchestrate && _to.isEmpty && members.isNotEmpty) _to.add(members.first);
      if ((m == SendMode.fanout || m == SendMode.discuss || m == SendMode.relay || m == SendMode.board) && _to.length < 2) {
        for (final id in members) {
          if (!_to.contains(id)) _to.add(id);
        }
      }
    });
    _rememberChatRecipients();
    _app?.rememberRoomSendMode(widget.room.roomId, _mode);
  }

  RunSummary? _effectiveTargetRun() {
    if (_orchForceNewRun) return null;
    final live = widget.room.activeRuns;
    if (live.isEmpty) return null;
    if (_orchTargetRunId != null) {
      final hit = live.where((r) => r.id == _orchTargetRunId).firstOrNull;
      if (hit != null) return hit;
    }
    return live.where((r) => r.id == widget.room.selectedRunId.value).firstOrNull ?? live.first;
  }

  Future<void> _controlActiveRun(Future<void> Function() action, String okText) async {
    if (_orchControlBusy) return;
    setState(() => _orchControlBusy = true);
    try {
      await action();
      if (mounted) {
        Toasts.of(context).show(okText);
      }
    } on Object catch (e) {
      if (mounted) {
        Toasts.of(context).show('操作失败：$e');
      }
    } finally {
      if (mounted) setState(() => _orchControlBusy = false);
    }
  }

  void _syncRecipientsWithRoom(List<String> members) {
    _to.removeWhere((id) => !members.contains(id));
    if (_mode.isChatMode) {
      // 对话：选几位就几位回答，一位都不选就是只发到群里。
      _mode = _chatModeFor(_to.length);
      _chatSubMode = _mode;
      return;
    }
    if (_mode != SendMode.orchestrate && _to.isEmpty && members.isNotEmpty) {
      _to.add(members.first);
    }
  }

  bool get _canSend =>
      (_text.text.trim().isNotEmpty || _readyAttachmentIds.isNotEmpty) &&
      !_sending &&
      _attachments.every((a) => a.attachmentId != null) &&
      !(_mode.usesBudget && _to.length < 2) &&
      (_mode == SendMode.group || _mode == SendMode.orchestrate || _to.isNotEmpty);

  Future<void> _pickFiles() async {
    final app = _app;
    if (app == null) return;
    final room = widget.room;
    if (!app.capabilities.messagesAttachments && !app.isDemo) {
      Toasts.of(context).show('当前主机未启用附件上传能力（messages.attachments）');
      return;
    }
    if (_attachments.length >= _maxAttachments) {
      Toasts.of(context).show('单条消息最多附加 16 个文件');
      return;
    }
    if (NativePlatform.isWeb) {
      try {
        final files = await pickBrowserFiles(_maxAttachments - _attachments.length);
        for (final file in files) {
          if (!mounted || widget.room != room || _attachments.length >= _maxAttachments) break;
          if (file.size > _maxAttachmentBytes) {
            Toasts.of(context).show('${file.name} 超过 25 MB 上限，已跳过');
            continue;
          }
          final bytes = await file.read();
          if (!mounted || widget.room != room) return;
          await _uploadBytes(file.name, bytes);
        }
      } on Object catch (error) {
        if (mounted) Toasts.of(context).show('读取附件失败 · $error');
      }
      return;
    }
    List<String> paths = const [];
    if (hasNativeBridge || NativePlatform.isMacOS) {
      try {
        final raw = await RemoteBackend.platform.invokeMethod<List<Object?>>('pickFiles');
        if (raw == null || raw.isEmpty) return;
        paths = [for (final p in raw) if (p is String && p.isNotEmpty) p];
      } on MissingPluginException {
        if (!mounted) return;
        Toasts.of(context).show('当前运行环境无原生文件选择器');
        return;
      } on Object catch (e) {
        if (!mounted) return;
        Toasts.of(context).show('打开文件选择器失败：$e');
        return;
      }
    } else {
      Toasts.of(context).show('当前平台无法选择本地文件');
      return;
    }
    for (final p in paths) {
      if (!mounted || widget.room != room || _attachments.length >= _maxAttachments) break;
      final f = File(p);
      final name = p.split(RegExp(r'[\\/]')).last;
      try {
        final size = await f.length();
        if (!mounted || widget.room != room) return;
        if (size > _maxAttachmentBytes) {
          Toasts.of(context).show('$name 超过 25 MB 上限，已跳过');
          continue;
        }
        final bytes = await f.readAsBytes();
        if (!mounted || widget.room != room) return;
        await _uploadBytes(name, bytes);
      } on Object catch (e) {
        if (!mounted || widget.room != room) return;
        Toasts.of(context).show('读取 $name 失败：$e');
      }
    }
  }

  Future<void> _pasteClipboardImage() async {
    final app = _app;
    if (app == null) return;
    final room = widget.room;
    if (!app.capabilities.messagesAttachments && !app.isDemo) {
      Toasts.of(context).show('当前主机未启用附件上传能力（messages.attachments）');
      return;
    }
    if (_attachments.length >= _maxAttachments) {
      Toasts.of(context).show('单条消息最多附加 16 个文件');
      return;
    }
    try {
      final bytes = await RemoteBackend.platform.invokeMethod<Uint8List>('readClipboardImage');
      if (!mounted || widget.room != room) return;
      if (bytes == null || bytes.isEmpty) {
        if (mounted) {
          Toasts.of(context).show('剪贴板里当前没有图片');
        }
        return;
      }
      final ts = DateTime.now().millisecondsSinceEpoch;
      await _uploadBytes('clipboard-$ts.bmp', bytes);
    } on MissingPluginException {
      if (mounted) {
        Toasts.of(context).show('当前运行环境不支持剪贴板图片读取');
      }
    } on Object catch (e) {
      if (mounted) {
        Toasts.of(context).show('读取剪贴板图片失败：$e');
      }
    }
  }

  Future<void> _uploadBytes(String filename, Uint8List bytes) async {
    final room = widget.room;
    if (_attachments.length >= _maxAttachments) return;
    if (bytes.length > _maxAttachmentBytes) {
      Toasts.of(context).show('$filename 超过 25 MB 上限');
      return;
    }
    final localId = newId('draft');
    final draft = room.draft;
    setState(() {
      _steer = null;
      draft.attachments.add(DraftAttachment(localId: localId, name: filename, size: bytes.length, uploading: true));
    });
    try {
      final meta = await room.backend.uploadAttachment(room.roomId, filename, bytes);
      if (!draft.attachments.any((item) => item.localId == localId)) {
        // The user removed this upload while the transfer was in flight.
        await room.backend.deleteAttachment(room.roomId, meta.id);
        return;
      }
      draft.updateAttachment(DraftAttachment(
        localId: localId, name: meta.name, size: meta.size > 0 ? meta.size : bytes.length,
        uploading: false, attachmentId: meta.id,
      ));
    } on Object catch (e) {
      draft.updateAttachment(DraftAttachment(
        localId: localId, name: filename, size: bytes.length, uploading: false, error: '$e',
      ));
    }
  }

  void _removeAttachment(DraftAttachment a) {
    setState(() => _attachments.removeWhere((x) => x.localId == a.localId));
    if (a.attachmentId != null) {
      unawaited(widget.room.backend.deleteAttachment(widget.room.roomId, a.attachmentId!).catchError((Object _) {}));
    }
  }

  Map<String, String> _liveTargets(AppController app) {
    final targets = <String, String>{};
    for (final id in _to) {
      final m = app.member(id)?.value;
      if (m != null && m.status.isBusy && m.turnKey != null) targets[id] = m.turnKey!;
    }
    // A live message may arrive before the corresponding presence update.
    final room = widget.room;
    for (var i = 0; i < room.count && targets.length < _to.length; i++) {
      final m = room.newest(i).value;
      if (m.isStreaming && _to.contains(m.authorId) && m.processRef != null) {
        targets.putIfAbsent(m.authorId, () => m.processRef!.turnKey);
      }
    }
    return targets;
  }

  Widget _deliveryPicker(AppController app, double width) {
    final room = widget.room;
    return ListenableBuilder(
      listenable: Listenable.merge([room, app.presenceTick, room.replyTo]),
      builder: (context, _) {
        late final targets = _liveTargets(app);
        final textOnly = _attachments.isEmpty && room.replyTo.value == null;
        final pick = _steer;
        final stale = pick != null && targets[pick.member] != pick.turn;
        final c = context.colors;
        final color = stale ? c.warning : pick != null ? c.accent : c.textSecondary;
        return PopupMenuButton<String>(
          key: const ValueKey('delivery-picker'),
          enabled: !_sending,
          color: c.cardHigh,
          shape: RoundedRectangleBorder(side: BorderSide(color: c.paneBorder), borderRadius: BorderRadius.circular(15)),
          offset: Offset(0, -58.0 - 48 * _to.length.clamp(1, 4)),
          tooltip: pick == null ? '选择排队或插话' : '本条只插话给 ${app.nameOf(pick.member)}',
          initialValue: pick?.member ?? '',
          onSelected: (id) {
            if (!mounted || room != widget.room || _sending) return;
            setState(() => _steer = id.isEmpty ? null : (member: id, turn: targets[id]!));
            _focus.requestFocus();
          },
          itemBuilder: (_) => [
            PopupMenuItem(value: '', child: Row(children: [
              Icon(Icons.schedule_rounded, size: 17, color: c.accent),
              const SizedBox(width: 9),
              const Flexible(child: Text('排队 · 按顺序发送')),
            ])),
            if (targets.isEmpty || !textOnly)
              PopupMenuItem(
                enabled: false,
                child: Text(!textOnly ? '插话仅支持纯文字' : '成员开始工作后可插话', style: TextStyle(color: c.textSecondary)),
              )
            else
              for (final id in targets.keys)
                PopupMenuItem(
                  value: id,
                  child: Row(children: [
                    MemberAvatar(memberId: id, size: 20, ring: false),
                    const SizedBox(width: 8),
                    Flexible(child: Text('插话给 ${app.nameOf(id)}${app.member(id)?.value.vendor == Vendor.openai ? '' : '（排入下一轮）'}')),
                  ]),
                ),
          ],
          child: SizedBox(
            width: width,
            height: 32,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              if (width > 63) ...[
                Icon(pick == null ? Icons.schedule_rounded : Icons.bolt_rounded, size: 14, color: color),
                const SizedBox(width: 3),
              ],
              Flexible(
                child: AnimatedSwitcher(
                  duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.fast,
                  child: Text(stale ? '已结束' : pick == null ? '排队' : '插话',
                    key: ValueKey((stale, pick)), maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color)),
                ),
              ),
              Icon(Icons.expand_more_rounded, size: 14, color: color),
            ]),
          ),
        );
      },
    );
  }

  Future<void> _send() async {
    if (!_canSend) return;
    final room = widget.room;
    final draft = _text.text;
    final body = draft.trim();
    final mode = _mode;
    final doneWhen = _doneWhen.text;
    final boardFields = {
      if (mode == SendMode.board)
        for (final item in _boardItems)
          for (final field in [item.title, item.paths, item.acceptance]) field: field.text,
    };
    final attachmentIds = _readyAttachmentIds;
    _app?.autocomplete.clearSuggestion();
    var confirmed = false;
    room.draft.beginSend();
    Json? boardPayload;
    if (_mode == SendMode.board) {
      final items = <Json>[];
      for (var i = 0; i < _boardItems.length; i++) {
        final b = _boardItems[i];
        final title = b.title.text.trim();
        if (title.isEmpty) continue;
        final paths = b.paths.text.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
        final accRaw = b.acceptance.text.trim();
        final accParts = accRaw.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
        items.add({
          'id': '$_boardDraftId-${b.id}',
          'title': title,
          if (paths.isNotEmpty) 'paths': paths,
          if (i > 0 && b.dependsOnPrev && items.isNotEmpty) 'dependsOn': [items.last['id']],
          if (accParts.length >= 2)
            'acceptance': {'argv': accParts}
          else if (accRaw.isNotEmpty)
            'acceptance': accRaw,
        });
      }
      if (items.isEmpty && body.isNotEmpty) {
        items.add({'id': '$_boardDraftId-item-1', 'title': body.length > 60 ? body.substring(0, 60) : body});
      }
      boardPayload = {'budget': _limit, 'items': items};
    }
    Json? orchPayload;
    final targetRun = _mode == SendMode.orchestrate ? _effectiveTargetRun() : null;
    if (_mode == SendMode.orchestrate) {
      orchPayload = targetRun != null
          ? {'runId': targetRun.id}
          : {
              if (_orchTemplateId != null) 'templateId': _orchTemplateId,
              'autoStart': _orchAutoStart,
              'observeOnly': _orchObserveOnly,
              'worktreeMode': _orchWorktreeMode.name,
            };
    }
    final app = _app;
    final members = _members;
    if (_debate.moderator != DebateOptions.autoModerator &&
        !_debate.userDecides &&
        !members.contains(_debate.moderator)) {
      _debate = _debate.copyWith(moderator: DebateOptions.autoModerator);
    }
    final discussion = app != null && _debating(app) ? _debate : null;
    try {
      final pick = _steer;
      if (pick != null && mode.isChatMode && app != null) {
        if (attachmentIds.isNotEmpty || room.replyTo.value != null || body.isEmpty) {
          Toasts.of(context).show('插话只支持纯文字。请改选排队以发送附件或引用。');
          return;
        }
        if (_liveTargets(app)[pick.member] != pick.turn) {
          setState(() => _steer = null);
          Toasts.of(context).show('原回合已结束，草稿已保留。再次发送将排队。');
          return;
        }
        final pending = _pendingSteer;
        final id = pending?.turn == pick.turn && pending?.text == body ? pending!.id : newId('steer');
        _pendingSteer = (turn: pick.turn, text: body, id: id);
        final receipt = await app.steerMember(room.roomId, pick.member,
          turnKey: pick.turn, text: body, clientMessageId: id);
        confirmed = receipt.delivered || receipt.mode == 'queued_next_turn';
        if (!mounted || widget.room != room) return;
        Toasts.of(context).show('${app.nameOf(pick.member)} · ${receipt.label}');
        if (!confirmed) return;
        _pendingSteer = null;
        _steer = null;
      } else {
        await room.send(
          body: body,
          mode: mode,
          recipients: (mode == SendMode.group || mode == SendMode.orchestrate) ? const [] : List.of(_to),
          // 接力 / 讨论不再设交接次数或轮数：走完一圈或讨论收敛就结束。
          doneWhen: mode.usesBudget ? doneWhen : null,
          attachmentIds: attachmentIds,
          board: boardPayload,
          orchestrate: orchPayload,
          discussion: discussion,
          allowMemberCalls: app == null ||
              !app.capabilities.memberCallsToggle ||
              app.settings.allowChatMemberCalls(app.composerPrefsKey(room.roomId)),
        );
        confirmed = true;
      }
      if (!mounted || widget.room != room) return;
      _app?.autocomplete.reportMessageSent(room.roomId);
      if (_text.text == draft) _app?.autocomplete.clearSuggestion();
      if (mode == SendMode.board) _boardDraftId = newId('board');
      if (_mode != mode) return;
      _app?.rememberRoomSendMode(room.roomId, mode);
      if (mode == SendMode.orchestrate) {
        _orchTemplateId = null;
        _orchTemplateName = null;
        _orchForceNewRun = false;
        _runLimitNotice = null;
        _runLimitActiveRunId = null;
      }
      if (mode.usesBudget && _doneWhen.text == doneWhen) _doneWhen.clear();
      if (mode == SendMode.board) {
        for (final bi in _boardItems) {
          for (final field in [bi.title, bi.paths, bi.acceptance]) {
            if (field.text == boardFields[field]) field.clear();
          }
        }
      }
    } on BackendException catch (e) {
      if (!mounted || widget.room != room) return;
      if (e.code == 'run_limit') {
        final active = e.details['activeRuns'];
        final first = active is List ? active.whereType<Map>().firstOrNull : null;
        _runLimitActiveRunId = first?['id']?.toString() ?? room.activeRuns.firstOrNull?.id;
        _runLimitNotice = '当前圆桌已有进行中的 Run，已达并发上限。请先结束当前 Run，或在主机设置里调高并发上限。';
      } else {
        final action = e.status == null || e.status! >= 500 ? '送达待确认，可重试' : '发送失败';
        Toasts.of(context).show('$action：${e.message}');
      }
    } on Object catch (e) {
      if (!mounted || widget.room != room) return;
      Toasts.of(context).show('发送失败：$e');
    } finally {
      room.draft.finishSend(confirmed: confirmed, text: draft, sentIds: attachmentIds);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final key = e.logicalKey;
    final enter = key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;
    final composing = _text.value.isComposingRangeValid && !_text.value.composing.isCollapsed;
    if (composing) return KeyEventResult.ignored;
    final suggestions = _suggestions();
    if (suggestions.isNotEmpty) {
      if (enter || key == LogicalKeyboardKey.tab) {
        _pickMention(suggestions.first);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.escape) {
        setState(() => _mention = null);
        return KeyEventResult.handled;
      }
    }
    if (_paths.visible) {
      if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
        _paths.move(key == LogicalKeyboardKey.arrowDown ? 1 : -1);
        return KeyEventResult.handled;
      }
      final current = _paths.current;
      if (current != null && (key == LogicalKeyboardKey.tab || (enter && !HardwareKeyboard.instance.isShiftPressed))) {
        _pickPath(current);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.escape) {
        _paths.dismiss();
        return KeyEventResult.handled;
      }
    }

    final app = _app;
    if (app != null) {
      final sc = app.settings.autocompleteShortcuts;
      final ac = app.autocomplete;

      if (sc.openSettings.matches(e)) {
        unawaited(showSettingsSheet(context, initialTab: SettingsTab.autocomplete));
        return KeyEventResult.handled;
      }
      if (ac.enabled) {
        if (ac.hasSuggestion && sc.acceptAll.matches(e)) {
          _acceptGhostAll();
          return KeyEventResult.handled;
        }
        if (ac.hasSuggestion && sc.acceptWord.matches(e)) {
          _acceptGhostWord();
          return KeyEventResult.handled;
        }
        if (ac.hasSuggestion && key == LogicalKeyboardKey.escape) {
          ac.dismiss(roomId: widget.room.roomId);
          return KeyEventResult.handled;
        }
        if (sc.refreshPredict.matches(e)) {
          _schedulePredict(force: true);
          return KeyEventResult.handled;
        }
        if (sc.cycleStyle.matches(e)) {
          unawaited(ac.cycleStyle().then((next) {
            if (mounted && _text.text.trim().length >= ac.settings.minChars) {
              _schedulePredict(force: true);
            }
          }));
          return KeyEventResult.handled;
        }
      }
    }

    if (key == LogicalKeyboardKey.keyV &&
        HardwareKeyboard.instance.isControlPressed &&
        HardwareKeyboard.instance.isShiftPressed &&
        NativePlatform.isWindows) {
      unawaited(_pasteClipboardImage());
      return KeyEventResult.handled;
    }
    if (enter && !_mobile && !HardwareKeyboard.instance.isShiftPressed) {
      _send();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && widget.room.replyTo.value != null) {
      widget.room.replyTo.value = null;
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _modeHint(AppController app) {
    final hint = _baseModeHint(app);
    if (_mode == SendMode.orchestrate || _mode == SendMode.group) return hint;
    // 人工席位轮到时要你转交：提前说清楚，免得以为它会自己回答。
    final manual = [for (final id in _to) if (app.member(id)?.value.vendor == Vendor.manual) app.nameOf(id)];
    return manual.isEmpty ? hint : '$hint；${manual.join('、')}是人工席位，轮到时由你转交';
  }

  String _baseModeHint(AppController app) {
    final names = [for (final id in _to) app.nameOf(id)];
    final targetRun = _mode == SendMode.orchestrate ? _effectiveTargetRun() : null;
    // 主机支持成员互相点名时，对话里的成员可以自己找别人交流、质疑、求助。
    final calls = (app.capabilities.membersCalls || app.isDemo) &&
        (!app.capabilities.memberCallsToggle || app.settings.allowChatMemberCalls(app.composerPrefsKey(widget.room.roomId)));
    return switch (_mode) {
      // 上方的运行条已经写着是哪一次运行，这里只说能说什么。
      SendMode.orchestrate => targetRun != null
          ? '对指挥者说（如：进展如何、调整分工、换人）…'
          : '说出目标和要求，指挥者会先拟好分工请你确认…',
      SendMode.group => '发到群里，不指定成员回答…',
      SendMode.direct => names.isEmpty
          ? '选择一位成员'
          : calls ? '问 ${names.first}，可邀请其他成员协作…' : '仅由 ${names.first} 回答…',
      SendMode.fanout => calls && names.length > 1
          ? '发给 ${names.join('、')}，允许成员交流…'
          : '由 ${names.join('、')} 各自回答…',
      SendMode.discuss => names.length < 2
          ? '讨论至少选择两位成员'
          : _debating(app)
              ? '${names.join('、')} 先各自${_debate.blind ? '独立' : ''}给出观点，再互相质疑和回应，'
                  '直到分歧解决或不再有新进展，最后由${_moderatorName(app, _members)}给出结论'
              : '${names.join('、')} 轮流发言、互相评价，直到大家都认可',
      SendMode.relay => names.length < 2
          ? '接力至少需要两位成员'
          : '从 ${names.first} 开始，依次交给 ${names.skip(1).join(' → ')}，每人一棒，最后一棒的回复就是结果',
      SendMode.board => names.isEmpty
          ? '看板协作请选择至少一位参与成员'
          : '下发看板协作任务（预算 $_limit），${names.join('、')} 按依赖自动认领并过验收门禁',
    };
  }

  Future<void> _pickOrchTemplate() async {
    final tpl = await showOrchestratorTemplatesSheet(
      context,
      roomId: widget.room.roomId,
      saveFromRun: widget.room.selectedRun,
    );
    if (tpl == null || !mounted) return;
    setState(() {
      _mode = SendMode.orchestrate;
      _orchForceNewRun = true;
      _orchTargetRunId = null;
      _orchTemplateId = tpl.id;
      _orchTemplateName = tpl.name;
      if (_text.text.trim().isEmpty) {
        _text.text = '按模板「${tpl.name}」执行：';
      }
    });
    _app?.rememberRoomSendMode(widget.room.roomId, SendMode.orchestrate);
    _focus.requestFocus();
  }

  int get _activeOrchOptionCount =>
      (_orchObserveOnly ? 1 : 0) +
      (_orchAutoStart ? 1 : 0) +
      (_orchTemplateId != null ? 1 : 0) +
      (!_orchObserveOnly && _orchWorktreeMode != WorktreeMode.auto ? 1 : 0);

  Widget _buildOrchOptionsMenu(BuildContext context, AppController app) {
    final c = context.colors;
    final optCount = _activeOrchOptionCount;
    return PopupMenuButton<String>(
      tooltip: '指挥选项（只读观察 / 直接开始 / 隔离 / 模板 / 分工习惯）',
      onSelected: (value) {
        switch (value) {
          case 'observe':
            setState(() => _orchObserveOnly = !_orchObserveOnly);
          case 'autoStart':
            setState(() => _orchAutoStart = !_orchAutoStart);
          case 'wt_auto':
            setState(() => _orchWorktreeMode = WorktreeMode.auto);
          case 'wt_always':
            setState(() => _orchWorktreeMode = WorktreeMode.always);
          case 'wt_serialize':
            setState(() => _orchWorktreeMode = WorktreeMode.serialize);
          case 'template':
            unawaited(_pickOrchTemplate());
          case 'habits':
            unawaited(showOrchestratorHabitsSheet(context, roomId: widget.room.roomId));
          case 'console':
            app.openOrchestratorConsole(targetRoomId: widget.room.roomId);
        }
      },
      itemBuilder: (context) => [
        CheckedPopupMenuItem<String>(
          value: 'observe',
          checked: _orchObserveOnly,
          child: const Text('只读观察（不修改工作区）'),
        ),
        CheckedPopupMenuItem<String>(
          value: 'autoStart',
          checked: _orchAutoStart,
          child: const Text('直接开始（跳过确认）'),
        ),
        if (!_orchObserveOnly) ...[
          const PopupMenuDivider(),
          CheckedPopupMenuItem<String>(
            value: 'wt_auto',
            checked: _orchWorktreeMode == WorktreeMode.auto,
            child: const Text('隔离策略：智能隔离（推荐）'),
          ),
          CheckedPopupMenuItem<String>(
            value: 'wt_always',
            checked: _orchWorktreeMode == WorktreeMode.always,
            child: const Text('隔离策略：始终隔离'),
          ),
          CheckedPopupMenuItem<String>(
            value: 'wt_serialize',
            checked: _orchWorktreeMode == WorktreeMode.serialize,
            child: const Text('隔离策略：串行排队'),
          ),
        ],
        const PopupMenuDivider(),
        PopupMenuItem<String>(
          value: 'template',
          child: Row(
            children: [
              const Icon(Icons.bookmarks_outlined, size: 16),
              const SizedBox(width: 8),
              Text(_orchTemplateName != null ? '模板：$_orchTemplateName' : '从常用模板发起…'),
            ],
          ),
        ),
        const PopupMenuItem<String>(
          value: 'habits',
          child: Row(
            children: [
              Icon(Icons.auto_awesome_outlined, size: 16),
              SizedBox(width: 8),
              Text('分工习惯与建议…'),
            ],
          ),
        ),
        if (!widget.inOrchestrator) ...[
          const PopupMenuDivider(),
          const PopupMenuItem<String>(
            value: 'console',
            child: Row(
              children: [
                Icon(Icons.hub_outlined, size: 16),
                SizedBox(width: 8),
                Text('打开指挥台视图'),
              ],
            ),
          ),
        ],
      ],
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: optCount > 0 ? c.accentSoft : c.cardHigh,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: optCount > 0 ? c.accent : c.paneBorder),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.tune_rounded, size: 14, color: optCount > 0 ? c.accent : c.textSecondary),
            const SizedBox(width: 5),
            Text(
              optCount > 0 ? '指挥选项 ($optCount)' : '指挥选项',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: optCount > 0 ? c.accent : c.textSecondary,
              ),
            ),
            Icon(Icons.arrow_drop_down_rounded, size: 16, color: optCount > 0 ? c.accent : c.textSecondary),
          ],
        ),
      ),
    );
  }

  Widget _buildOrchestratorRunBar(BuildContext context, AppController app) {
    final c = context.colors;
    return ListenableBuilder(
      listenable: Listenable.merge([widget.room, widget.room.selectedRunId, app.hostMaxActiveRunsPerRoom]),
      builder: (context, _) {
        final liveRuns = widget.room.activeRuns;
        final target = _effectiveTargetRun();
        final limit = app.hostMaxActiveRunsPerRoom.value;
        final canStartMore = liveRuns.length < limit;

        if (target != null) {
          final stateColor = switch (target.state) {
            RunState.running => const Color(0xFF3BE6C4),
            RunState.draft || RunState.compiling => c.accent,
            RunState.waitingUser || RunState.paused => c.warning,
            RunState.done => c.success,
            RunState.stopped || RunState.failed => c.danger,
          };
          return Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: c.cardHigh,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.paneBorder),
              ),
              child: Row(
                children: [
                  Container(width: 7, height: 7, decoration: BoxDecoration(color: stateColor, shape: BoxShape.circle)),
                  const SizedBox(width: 7),
                  Expanded(
                    child: FitText('对「${target.title}」说话', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text)),
                  ),
                  const SizedBox(width: 6),
                  PopupMenuButton<String>(
                    tooltip: '切换说话对象或发起新运行',
                    onSelected: (v) {
                      if (v == '__new__') {
                        setState(() {
                          _orchForceNewRun = true;
                          _orchTargetRunId = null;
                        });
                      } else {
                        setState(() {
                          _orchForceNewRun = false;
                          _orchTargetRunId = v;
                          _runLimitNotice = null;
                        });
                        unawaited(widget.room.selectRun(v));
                      }
                    },
                    itemBuilder: (context) => [
                      for (final r in liveRuns)
                        CheckedPopupMenuItem<String>(
                          value: r.id,
                          checked: r.id == target.id,
                          child: FitText('${r.title}（${r.state.label}）'),
                        ),
                      const PopupMenuDivider(),
                      PopupMenuItem<String>(
                        value: '__new__',
                        child: Text(
                          canStartMore ? '发起新的指挥运行' : '发起新的指挥运行（需调高并发上限）',
                          style: TextStyle(color: canStartMore ? c.accent : c.textSecondary),
                        ),
                      ),
                    ],
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: c.codeBg,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: c.paneBorder),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('切换', style: TextStyle(fontSize: 11, color: c.textSecondary, fontWeight: FontWeight.w500)),
                          Icon(Icons.arrow_drop_down_rounded, size: 14, color: c.textSecondary),
                        ],
                      ),
                    ),
                  ),
                  if (widget.inOrchestrator) ...[
                    const SizedBox(width: 8),
                    if (target.state == RunState.running)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 0),
                          minimumSize: const Size(0, 28),
                        ),
                        onPressed: _orchControlBusy
                            ? null
                            : () => _controlActiveRun(() => widget.room.pauseRun(target.id), '已暂停运行'),
                        icon: const Icon(Icons.pause_rounded, size: 14),
                        label: const Text('暂停', style: TextStyle(fontSize: 11.5)),
                      ),
                    if (target.state == RunState.paused)
                      FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 0),
                          minimumSize: const Size(0, 28),
                        ),
                        onPressed: _orchControlBusy
                            ? null
                            : () => _controlActiveRun(() => widget.room.resumeRun(target.id), '已恢复运行'),
                        icon: const Icon(Icons.play_arrow_rounded, size: 14),
                        label: const Text('继续', style: TextStyle(fontSize: 11.5)),
                      ),
                    if (target.state.isLive) ...[
                      const SizedBox(width: 6),
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: c.danger,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 0),
                          minimumSize: const Size(0, 28),
                        ),
                        onPressed: _orchControlBusy
                            ? null
                            : () => _controlActiveRun(() => widget.room.stopRun(target.id), '已停止运行'),
                        icon: const Icon(Icons.stop_rounded, size: 14),
                        label: const Text('停止', style: TextStyle(fontSize: 11.5)),
                      ),
                    ],
                  ] else ...[
                    const SizedBox(width: 6),
                    Pressable(
                      onTap: () => app.openOrchestratorConsole(targetRoomId: widget.room.roomId, runId: target.id),
                      builder: (context, hi, _) => Text(
                        '打开指挥台',
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: hi ? c.text : c.accent),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        }

        // 无进行中 Run（或用户显式切到发起新 Run）
        return Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(
            children: [
              Icon(Icons.hub_outlined, size: 14, color: c.accent),
              const SizedBox(width: 6),
              Expanded(
                child: FitText(_orchAutoStart ? '已选直接开始：发送后将直接执行' : '指挥者会先拟定安排给你确认', style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
              ),
              if (_orchObserveOnly) ...[
                const SizedBox(width: 6),
                Tag('只读观察', color: c.accent, filled: true),
              ],
              if (_orchTemplateName != null) ...[
                const SizedBox(width: 6),
                Tag('模板：$_orchTemplateName', color: c.info, filled: true),
              ],
              if (liveRuns.isNotEmpty) ...[
                const SizedBox(width: 8),
                Pressable(
                  onTap: () => setState(() {
                    _orchForceNewRun = false;
                    _orchTargetRunId = liveRuns.first.id;
                    _runLimitNotice = null;
                  }),
                  builder: (context, hi, _) => Text(
                    '切回当前 Run',
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: hi ? c.text : c.accent),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildRunLimitBanner(BuildContext context, AppController app) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 7, 6, 7),
        decoration: BoxDecoration(
          color: c.warning.withValues(alpha: c.isDark ? 0.14 : 0.1),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(color: c.warning.withValues(alpha: 0.45)),
        ),
        child: Row(
          children: [
            Icon(Icons.warning_amber_rounded, size: 16, color: c.warning),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _runLimitNotice!,
                style: TextStyle(fontSize: 12, color: c.text),
              ),
            ),
            if (_runLimitActiveRunId != null)
              TextButton(
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: () {
                  final id = _runLimitActiveRunId!;
                  setState(() {
                    _orchForceNewRun = false;
                    _orchTargetRunId = id;
                    _runLimitNotice = null;
                  });
                  app.openOrchestratorConsole(targetRoomId: widget.room.roomId, runId: id);
                },
                child: const Text('查看当前 Run'),
              ),
            TextButton(
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              onPressed: () => showSettingsSheet(context, initialTab: SettingsTab.hostOps),
              child: const Text('主机设置'),
            ),
            IconAction(
              icon: Icons.close_rounded,
              size: 22,
              iconSize: 14,
              tooltip: '关闭提示',
              onTap: () => setState(() => _runLimitNotice = null),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _stopRoom(AppController app) async {
    if (_stopping) return;
    final room = widget.room;
    setState(() => _stopping = true);
    try {
      await app.backend.stopRoom(room.roomId);
      if (mounted && widget.room == room) Toasts.of(context).show('已发出停止本桌全部任务的指令');
    } on Object catch (error) {
      if (mounted && widget.room == room) Toasts.of(context).show('停止失败：$error');
    } finally {
      if (mounted && widget.room == room) setState(() => _stopping = false);
    }
  }

  Widget _memberCallsSwitch(BuildContext context, AppController app, bool narrow) {
    final prefsKey = app.composerPrefsKey(widget.room.roomId);
    final enabled = app.settings.allowChatMemberCalls(prefsKey);
    final c = context.colors;
    final ink = enabled ? c.accent : c.textSecondary;
    return Semantics(
      label: '允许成员交流', toggled: enabled,
      child: Pressable(
        key: const ValueKey('allow-member-calls'),
        tooltip: enabled ? '允许成员交流，点击改为独立回答' : '成员独立回答，点击允许交流',
        onTap: () => setState(() => app.settings.setChatMemberCalls(prefsKey, !enabled)),
        builder: (context, hi, _) => AnimatedContainer(
          duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          height: 30,
          decoration: BoxDecoration(
            color: enabled ? c.accentSoft : hi ? c.hover : c.card,
            borderRadius: BorderRadius.circular(15),
            border: Border.all(color: hi ? ink.withValues(alpha: .45) : c.paneBorder),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(enabled ? Icons.forum_outlined : Icons.speaker_notes_off_outlined, size: 15, color: ink),
            const SizedBox(width: 5),
            Text(narrow ? (enabled ? '交流' : '独立') : (enabled ? '允许成员交流' : '成员独立回答'),
                style: TextStyle(fontSize: 12, color: ink, fontWeight: FontWeight.w500)),
          ]),
        ),
      ),
    );
  }

  Widget _stopButton(BuildContext context, AppController app, bool narrow) {
    final c = context.colors;
    return Pressable(
      key: const ValueKey('stop-room-work'),
      tooltip: '停止本桌全部任务',
      onTap: _stopping ? null : () => _stopRoom(app),
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 34,
        padding: EdgeInsets.symmetric(horizontal: narrow ? 7 : 11),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          color: Color.alphaBlend(c.danger.withValues(alpha: hi ? .14 : .04), c.paneSolid),
          border: Border.all(color: c.danger.withValues(alpha: hi ? .38 : .16)),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (_stopping) OrbitSpinner(size: 16, color: c.danger)
          else Icon(Icons.stop_circle_outlined, size: 18, color: c.danger),
          if (!narrow) ...[
            const SizedBox(width: 5),
            Text('全停', style: TextStyle(fontSize: 12, color: c.danger, fontWeight: FontWeight.w500)),
          ],
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, cons) => _build(context, cons.maxWidth),
      );

  Widget _build(BuildContext context, double width) {
    final compact = widget.compact || width < 740;
    final narrow = width < 500;
    final app = AppScope.of(context);
    final c = context.colors;
    final members = _members;
    _syncRecipientsWithRoom(members);
    final suggestions = _suggestions();
    final hasOrch = app.showOrchestrator;

    final primary = _mode == SendMode.orchestrate
        ? 'orchestrate'
        : (_mode == SendMode.discuss ? 'discuss' : 'chat');
    final modePill = Wrap(
      spacing: 6,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SizedBox(
          width: hasOrch ? (narrow ? 164 : 202) : (narrow ? 116 : 146),
          child: SegmentedPill<String>(
            values: ['chat', if (hasOrch) 'orchestrate', 'discuss'],
            selected: primary,
            label: (k) => switch (k) {
              'orchestrate' => '指挥',
              'chat' => '对话',
              _ => '讨论',
            },
            onChanged: (k) {
              if (k == 'orchestrate') {
                _setMode(SendMode.orchestrate);
              } else if (k == 'discuss') {
                _setMode(SendMode.discuss);
              } else {
                _setMode(_chatSubMode);
              }
            },
            icon: narrow ? null : (k) => switch (k) {
              'orchestrate' => Icons.hub_outlined,
              'discuss' => Icons.groups_outlined,
              _ => Icons.chat_bubble_outline_rounded,
            },
            height: 34,
          ),
        ),
        if (app.settings.showLegacySendModes || _mode == SendMode.relay || _mode == SendMode.board) ...[
        PopupMenuButton<SendMode>(
          tooltip: '旧版发送方式（接力 / 看板协作）',
          onSelected: _setMode,
          itemBuilder: (context) => [
            const PopupMenuItem(value: SendMode.relay, child: Text('接力：按顺序一个接一个回答')),
            if (app.capabilities.boardCollaboration || app.isDemo)
              const PopupMenuItem(value: SendMode.board, child: Text('看板协作：按工作项分工完成')),
          ],
          child: Container(
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: (_mode == SendMode.relay || _mode == SendMode.board) ? c.accentSoft : c.cardHigh,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: (_mode == SendMode.relay || _mode == SendMode.board) ? c.accent : c.paneBorder,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _mode == SendMode.relay
                      ? '接力'
                      : (_mode == SendMode.board ? '看板' : '更多'),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: (_mode == SendMode.relay || _mode == SendMode.board) ? c.accent : c.textSecondary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                Icon(Icons.arrow_drop_down_rounded, size: 16, color: c.textSecondary),
              ],
            ),
          ),
        ),
        ],
      ],
    );

    final Widget rightStrip;
    if (_mode == SendMode.orchestrate) {
      rightStrip = _buildOrchOptionsMenu(context, app);
    } else {
      final stripLabel = switch (_mode) {
        SendMode.discuss => '参加讨论',
        SendMode.relay => '接力顺序',
        SendMode.board => '参与成员',
        _ => '请谁回答',
      };
      rightStrip = SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            if (!narrow || members.isEmpty) ...[
              Tooltip(
                message: _mode.isChatMode ? '点头像选择谁来回答；可以多选，一位都不选就只发到群里' : '点头像增减参与的成员',
                child: Text(stripLabel, style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
              ),
              const SizedBox(width: 8),
            ],
            for (final id in members) ...[
              _RecipientChip(
                memberId: id,
                dense: width < 365,
                selected: _to.contains(id),
                order: _mode == SendMode.relay && _to.contains(id) ? _to.indexOf(id) + 1 : null,
                onTap: () => _toggle(id),
              ),
              SizedBox(width: width < 365 ? 2 : 6),
            ],
          ],
        ),
      );
    }

    final footer = _AutocompleteMicroBar.visibleFor(app.autocomplete);
    final hint = _steer != null
        ? '仅插话给 ${app.nameOf(_steer!.member)} · 本条有效'
        : _mobile || footer || narrow ? _modeHint(app) : '${_modeHint(app)}  ·  Enter 发送';
    final short = MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom < 460;
    final field = Focus(
      onKeyEvent: _onKey,
      // 行内灰字可能多占一行、组字时又会隐藏：起草期间高度只增不减，发出或清空后才回落。
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: _focus.requestFocus,
        child: _StickyHeight(
          resetKey: (_draftEpoch, short),
          child: TextField(
            controller: _text,
            focusNode: _focus,
            minLines: 1,
            maxLines: short ? 3 : 7,
            keyboardType: TextInputType.multiline,
            textInputAction: TextInputAction.newline,
            style: TextStyle(fontSize: 14, height: 1.5, color: c.text),
            cursorColor: c.accent,
            decoration: InputDecoration(
              isDense: true,
              border: InputBorder.none,
              hintText: hint,
              // 手机上提示语可以占两行，说明完整而不是被截断。
              hintMaxLines: narrow ? 2 : 1,
              hintStyle: TextStyle(color: c.textSecondary, fontSize: 13.5, overflow: TextOverflow.ellipsis),
              contentPadding: const EdgeInsets.fromLTRB(0, 9, 0, 6),
            ),
          ),
        ),
      ),
    );

    final attachments = app.capabilities.messagesAttachments || app.isDemo;
    final pickerWidth = _mode.isChatMode && _to.isNotEmpty && app.capabilities.turnsSteer
        ? (width < 300 ? 50.0 : 70.0) : 0.0;
    final toolsWidth = 32.0 + (attachments ? 34 : 0) + (attachments && NativePlatform.isWindows ? 30 : 0) + 5 + 32 + pickerWidth;
    final tools = Row(mainAxisSize: MainAxisSize.min, children: [
      ListenableBuilder(
        listenable: app.autocomplete,
        builder: (context, _) => _AutocompleteTriggerButton(
          ac: app.autocomplete,
          onTap: () => showSettingsSheet(context, initialTab: SettingsTab.autocomplete),
        ),
      ),
      if (app.capabilities.messagesAttachments || app.isDemo) ...[
        const SizedBox(width: 2),
        IconAction(
          icon: Icons.attach_file_rounded,
          size: 32,
          iconSize: 18,
          tooltip: '附加文件（支持多选，最多 16 个）',
          badge: _attachments.length,
          onTap: _pickFiles,
        ),
        if (NativePlatform.isWindows)
          IconAction(
            icon: Icons.add_photo_alternate_outlined,
            size: 30,
            iconSize: 17,
            tooltip: '粘贴剪贴板截图（Ctrl+Shift+V）',
            onTap: _pasteClipboardImage,
          ),
      ],
      const Spacer(),
      if (pickerWidth > 0) _deliveryPicker(app, pickerWidth),
      _SendButton(
        enabled: _canSend && !(_mode.usesBudget && _to.length < 2),
        sending: _sending,
        mode: _mode,
        compact: compact,
        onTap: _send,
      ),
    ]);
    final surface = GlassPanel(
      radius: Radii.panel,
      padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
      color: c.paneSolid.withValues(alpha: VisualPrefs.glassOf(context) ? .83 : 1),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(child: Align(alignment: Alignment.centerLeft, child: rightStrip)),
            if (_mode.isChatMode && app.capabilities.memberCallsToggle)
              _memberCallsSwitch(context, app, narrow),
          ]),
          if (_mode == SendMode.orchestrate) _buildOrchestratorRunBar(context, app),
          if (app.capabilities.recallMessages) QueueBar(key: ValueKey(widget.room.roomId), room: widget.room),
          AnimatedSize(
            duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.bottomCenter,
            child: _steer == null ? const SizedBox(width: double.infinity) : Row(children: [
              Icon(Icons.bolt_rounded, size: 16, color: c.accent),
              Expanded(child: Text('本条仅插话给 ${app.nameOf(_steer!.member)}',
                maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: c.accent))),
              IconAction(icon: Icons.close_rounded, size: 28, iconSize: 15, tooltip: '改为排队',
                onTap: _sending ? null : () => setState(() => _steer = null)),
            ]),
          ),
          if (_runLimitNotice != null) _buildRunLimitBanner(context, app),
          ValueListenableBuilder<Message?>(
            valueListenable: widget.room.replyTo,
            builder: (context, reply, _) => AnimatedSize(
              duration: Motion.medium,
              curve: Motion.emphasized,
              alignment: Alignment.topCenter,
              child: reply == null
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: _ReplyBar(message: reply, onClose: () => widget.room.replyTo.value = null),
                    ),
            ),
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topCenter,
            child: suggestions.isEmpty
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: _MentionBar(ids: suggestions, onPick: _pickMention),
                  ),
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topCenter,
            child: !_paths.visible || suggestions.isNotEmpty
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: PathSuggestPanel(
                      controller: _paths,
                      projectName: app.projects.where((p) => p.id == _projectId).firstOrNull?.name ?? '项目',
                      onPick: _pickPath,
                    ),
                  ),
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topCenter,
            child: _attachments.isEmpty
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.only(top: 7),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final a in _attachments)
                          _DraftAttachmentChip(
                            attachment: a,
                            onPreview: a.attachmentId == null
                                ? null
                                : () => showFilePreviewSheet(
                                      context,
                                      PreviewTarget.attachment(
                                        roomId: widget.room.roomId,
                                        attachmentId: a.attachmentId!,
                                        title: a.name,
                                      ),
                                    ),
                            onRemove: _sending ? null : () => _removeAttachment(a),
                          ),
                      ],
                    ),
                  ),
          ),
          const SizedBox(height: 7),
          ListenableBuilder(
            listenable: _focus,
            builder: (context, child) => AnimatedContainer(
              duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
              curve: Motion.emphasized,
              padding: EdgeInsets.fromLTRB(narrow ? 8 : 12, 4, 6, 6),
              decoration: BoxDecoration(
                color: c.isDark ? Colors.black.withValues(alpha: .2) : Colors.white.withValues(alpha: .86),
                borderRadius: BorderRadius.circular(15),
                border: Border.all(color: _focus.hasFocus ? c.accent.withValues(alpha: .6) : c.paneBorder),
                boxShadow: [BoxShadow(color: c.accent.withValues(alpha: _focus.hasFocus ? .10 : 0), blurRadius: 14)],
              ),
              child: child,
            ),
            // Keep one editable subtree when the tools slide under the draft.
            child: LayoutBuilder(builder: (context, box) => TweenAnimationBuilder<double>(
              tween: Tween(end: narrow ? 1 : 0),
              duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
              curve: Motion.emphasized,
              child: field,
              builder: (_, t, input) => Stack(children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(5 * t, 0, (toolsWidth + 6) * (1 - t) + 5 * t, 36 * t),
                  child: input,
                ),
                Positioned(
                  right: 0,
                  bottom: 0,
                  width: toolsWidth + (box.maxWidth - toolsWidth) * t,
                  child: tools,
                ),
              ]),
            )),
          ),
          ListenableBuilder(
            listenable: Listenable.merge([app.autocomplete, app.settings]),
            builder: (context, _) => _AutocompleteMicroBar(
              ac: app.autocomplete,
              shortcuts: app.settings.autocompleteShortcuts,
              compact: widget.compact,
              onAcceptAll: _acceptGhostAll,
              onAcceptWord: _acceptGhostWord,
              onDismiss: () => app.autocomplete.dismiss(roomId: widget.room.roomId),
              onCycleStyle: () {
                unawaited(app.autocomplete.cycleStyle().then((_) {
                  if (mounted && _text.text.trim().length >= app.autocomplete.settings.minChars) {
                    _schedulePredict(force: true);
                  }
                }));
              },
              onOpenSettings: () => showSettingsSheet(context, initialTab: SettingsTab.autocomplete),
            ),
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topCenter,
            child: _debating(app)
                ? Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: _DebateOptionsBar(
                      options: _debate,
                      participants: List.of(_to),
                      members: members,
                      autoModerator: _autoModerator(members),
                      onChanged: (v) => setState(() => _debate = v),
                    ),
                  )
                : _mode.usesBudget
                ? Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: _RelayOptions(
                      discuss: _mode == SendMode.discuss,
                      doneWhen: _doneWhen,
                    ),
                  )
                : _mode.isBoard
                    ? Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: _BoardMissionOptions(
                          limit: _limit,
                          items: _boardItems,
                          onLimit: (v) => setState(() => _limit = v),
                          onAddItem: () => setState(() {
                            _boardItems.add(_DraftBoardItem(
                              id: 'item-${_nextBoardItem++}',
                              title: TextEditingController(),
                              paths: TextEditingController(),
                              acceptance: TextEditingController(),
                              dependsOnPrev: true,
                            ));
                          }),
                          onRemoveItem: (idx) => setState(() {
                            if (_boardItems.length > 1) _boardItems.removeAt(idx).dispose();
                          }),
                          onToggleDep: (idx) => setState(() => _boardItems[idx].dependsOnPrev = !_boardItems[idx].dependsOnPrev),
                        ),
                      )
                    : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ?widget.header,
        Row(children: [
          Expanded(child: Align(
            alignment: Alignment.centerLeft,
            child: GlassPanel(radius: 17, color: c.paneSolid, blur: false, child: modePill),
          )),
          if (app.capabilities.roomTokenUsage) ...[
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: width * (narrow ? .43 : .38)),
              child: TokenCapsule(key: ValueKey(widget.room.roomId), roomId: widget.room.roomId, dense: width < 365),
            ),
          ],
          if (app.capabilities.stopRoomWork)
            ListenableBuilder(
              listenable: Listenable.merge([app.roomsTick, app.presenceTick, app.offline, if (app.isDemo) widget.room]),
              builder: (context, _) {
                final visible = _stopping || app.roomActive(widget.room.roomId);
                return TweenAnimationBuilder<double>(
                  tween: Tween(end: visible ? 1 : 0),
                  duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
                  curve: Motion.emphasized,
                  child: Padding(padding: const EdgeInsets.only(left: 6), child: _stopButton(context, app, narrow)),
                  builder: (_, t, button) => t == 0 ? const SizedBox.shrink() : ClipRect(
                    child: Align(widthFactor: t, alignment: Alignment.centerRight,
                      child: IgnorePointer(ignoring: !visible, child: Opacity(opacity: t, child: button))),
                  ),
                );
              },
            ),
        ]),
        const SizedBox(height: 8),
        Stack(children: [surface, const Positioned.fill(child: UltraRim())]),
      ],
    );
  }
}

class _DraftAttachmentChip extends StatelessWidget {
  const _DraftAttachmentChip({required this.attachment, this.onPreview, required this.onRemove});
  final DraftAttachment attachment;
  final VoidCallback? onPreview;
  final VoidCallback? onRemove;

  static String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final visual = fileVisualOf(attachment.name);
    final tint = attachment.error != null ? c.danger : visual.color(c.isDark);
    return Pressable(
      onTap: onPreview,
      tooltip: attachment.error ?? '${attachment.name}（${_fmtBytes(attachment.size)}）',
      pressScale: 0.97,
      builder: (context, hi, _) => Container(
        constraints: const BoxConstraints(maxWidth: 230),
        padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
        decoration: BoxDecoration(
          color: tint.withValues(alpha: hi ? 0.18 : 0.11),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: tint.withValues(alpha: 0.32)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (attachment.uploading)
              SizedBox(width: 13, height: 13, child: OrbitSpinner(color: tint))
            else
              Icon(attachment.error != null ? Icons.error_outline_rounded : visual.icon, size: 14, color: tint),
            const SizedBox(width: 6),
            Flexible(
              child: FitText(attachment.error == null ? attachment.name : '${attachment.name} 上传失败，请移除或重新添加', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.text)),
            ),
            const SizedBox(width: 5),
            Text(_fmtBytes(attachment.size), style: monoStyle(context, size: 10, color: c.textTertiary)),
            const SizedBox(width: 2),
            IconAction(
              icon: Icons.close_rounded,
              size: 20,
              iconSize: 13,
              tooltip: '移除附件',
              onTap: onRemove,
            ),
          ],
        ),
      ),
    );
  }
}

class _RecipientChip extends StatelessWidget {
  const _RecipientChip({required this.memberId, required this.selected, required this.onTap, required this.dense, this.order});
  final String memberId;
  final bool dense;
  final bool selected;
  final int? order;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final style = memberStyle(memberId);
    final ink = style.ink(c.isDark);
    return Pressable(
      onTap: onTap,
      pressScale: 0.93,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.medium,
        curve: Motion.emphasized,
        height: 30,
        padding: dense ? const EdgeInsets.symmetric(horizontal: 4) : const EdgeInsets.fromLTRB(4, 0, 10, 0),
        decoration: BoxDecoration(
          color: selected ? ink.withValues(alpha: c.isDark ? 0.2 : 0.12) : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(15),
          border: Border.all(color: selected ? ink.withValues(alpha: 0.45) : Colors.transparent),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ValueListenableBuilder<Member>(
              valueListenable: app.member(memberId) ?? ValueNotifier(Member(id: memberId, name: memberId, vendor: Vendor.openai, model: '')),
              builder: (context, m, _) => MemberAvatar(memberId: memberId, size: dense ? 19 : 22, ring: m.status.isActive, status: m.status),
            ),
            SizedBox(width: dense ? 4 : 6),
            Text(
              app.nameOf(memberId),
              style: TextStyle(
                fontSize: dense ? 11.5 : 12.5,
                fontWeight: FontWeight.w500,
                color: selected ? c.text : c.textSecondary,
              ),
            ),
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.spring,
              child: order == null
                  ? const SizedBox.shrink()
                  : Container(
                      margin: const EdgeInsets.only(left: 6),
                      width: 16,
                      height: 16,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(color: ink, shape: BoxShape.circle),
                      child: Text(
                        '$order',
                        style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: Colors.white, height: 1),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReplyBar extends StatelessWidget {
  const _ReplyBar({required this.message, required this.onClose});
  final Message message;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final style = memberStyle(message.authorId);
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
      decoration: BoxDecoration(
        color: style.solid.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border(left: BorderSide(color: style.solid, width: 2.5)),
      ),
      child: Row(
        children: [
          Icon(Icons.reply_rounded, size: 15, color: style.solid),
          const SizedBox(width: 6),
          Text('回复 ${app.nameOf(message.authorId)}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: style.solid)),
          const SizedBox(width: 8),
          Expanded(
            child: FitText(message.body.replaceAll('\n', ' '), style: TextStyle(fontSize: 12, color: c.textSecondary)),
          ),
          IconAction(icon: Icons.close_rounded, size: 24, iconSize: 14, tooltip: '取消引用（Esc）', onTap: onClose),
        ],
      ),
    );
  }
}

class _MentionBar extends StatelessWidget {
  const _MentionBar({required this.ids, required this.onPick});
  final List<String> ids;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return Row(
      children: [
        Text('提及', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
        const SizedBox(width: 8),
        for (var i = 0; i < ids.length; i++) ...[
          FadeSlideIn(
            delay: Duration(milliseconds: 40 * i),
            offset: const Offset(0, 6),
            child: Pressable(
              onTap: () => onPick(ids[i]),
              builder: (context, hi, _) => AnimatedContainer(
                duration: Motion.fast,
                padding: const EdgeInsets.fromLTRB(4, 3, 10, 3),
                decoration: BoxDecoration(
                  color: i == 0 || hi ? memberStyle(ids[i]).solid.withValues(alpha: 0.16) : c.hover,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MemberAvatar(memberId: ids[i], size: 20, ring: false),
                    const SizedBox(width: 6),
                    Text('@${app.nameOf(ids[i])}', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text)),
                    if (i == 0) ...[
                      const SizedBox(width: 6),
                      Text('Tab', style: monoStyle(context, size: 10, color: c.textTertiary)),
                    ],
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
        ],
      ],
    );
  }
}

/// 讨论协议的发起参数：主持人、盲答立论、轮值反方。不设轮数：分歧解决或一轮下来没有新进展时由主持人裁决。
class _DebateOptionsBar extends StatelessWidget {
  const _DebateOptionsBar({
    required this.options,
    required this.participants,
    required this.members,
    required this.autoModerator,
    required this.onChanged,
  });

  final DebateOptions options;
  final List<String> participants;
  final List<String> members;
  final String? autoModerator;
  final ValueChanged<DebateOptions> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final app = AppScope.of(context);
    final auto = autoModerator;
    final moderatorLabel = switch (options.moderator) {
      DebateOptions.autoModerator => auto == null ? '自动' : '${app.nameOf(auto)}（自动）',
      DebateOptions.userModerator => '我来裁决',
      final id => members.contains(id) ? app.nameOf(id) : '自动',
    };
    final moderator = PopupMenuButton<String>(
      tooltip: '主持人：不带立场，最后给出裁决、保留分歧与需要你决定的点',
      onSelected: (v) => onChanged(options.copyWith(moderator: v)),
      itemBuilder: (context) => [
        CheckedPopupMenuItem<String>(
          value: DebateOptions.autoModerator,
          checked: options.moderator == DebateOptions.autoModerator,
          child: Text(auto == null ? '自动' : '自动（${app.nameOf(auto)}）'),
        ),
        const PopupMenuDivider(),
        for (final id in members)
          CheckedPopupMenuItem<String>(
            value: id,
            checked: options.moderator == id,
            child: Text(participants.contains(id) ? '${app.nameOf(id)}（也在讨论中）' : app.nameOf(id)),
          ),
        const PopupMenuDivider(),
        CheckedPopupMenuItem<String>(
          value: DebateOptions.userModerator,
          checked: options.userDecides,
          child: const Text('我来裁决'),
        ),
      ],
      child: _DebateChip(icon: Icons.gavel_rounded, label: '主持 · $moderatorLabel', active: true),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 2, 2, 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          moderator,
          _DebateChip(
            icon: options.blind ? Icons.visibility_off_outlined : Icons.visibility_outlined,
            label: '盲答立论',
            active: options.blind,
            tooltip: '立论阶段各自独立作答，看不到彼此的答案，避免被第一位的观点带偏',
            onTap: () => onChanged(options.copyWith(blind: !options.blind)),
          ),
          _DebateChip(
            icon: Icons.theater_comedy_outlined,
            label: '轮值反方',
            active: options.devilsAdvocate,
            tooltip: '每轮质询轮流指派一位成员，专门论证与多数相反的最强方案',
            onTap: () => onChanged(options.copyWith(devilsAdvocate: !options.devilsAdvocate)),
          ),
          Tooltip(
            message: '每轮质询后，被质询的人逐条回应；分歧都处理完、各方都表示可以收敛，'
                '或一轮下来没有新的实质进展时，主持人给出结论',
            child: Text('不限轮数', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
          ),
        ],
      ),
    );
  }
}

class _DebateChip extends StatelessWidget {
  const _DebateChip({required this.icon, required this.label, required this.active, this.onTap, this.tooltip});

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback? onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = active ? c.accent : c.textTertiary;
    final chip = AnimatedContainer(
      duration: Motion.fast,
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: active ? c.accent.withValues(alpha: c.isDark ? 0.16 : 0.1) : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: active ? c.accent.withValues(alpha: 0.32) : c.paneBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: fg),
          const SizedBox(width: 5),
          Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: active ? c.text : c.textSecondary)),
        ],
      ),
    );
    if (onTap == null) return chip;
    return Pressable(onTap: onTap, tooltip: tooltip, child: chip);
  }
}

/// 接力 / 旧式讨论的完成条件（可选）。不再设交接次数：每人一棒走完，或成员表示可以收敛就结束。
class _RelayOptions extends StatelessWidget {
  const _RelayOptions({required this.discuss, required this.doneWhen});
  final bool discuss;
  final TextEditingController doneWhen;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final field = Container(
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.paneBorder),
      ),
      child: Row(
        children: [
          Icon(Icons.flag_outlined, size: 15, color: c.textTertiary),
          const SizedBox(width: 6),
          Expanded(
            child: TextField(
              controller: doneWhen,
              style: TextStyle(fontSize: 12.5, color: c.text),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: discuss ? '收敛目标，例如：形成一致方案并写入双轨纪要' : '完成条件，例如：Sol 提交测试并由我审阅',
                hintStyle: TextStyle(fontSize: 12.5, color: c.textTertiary),
              ),
            ),
          ),
        ],
      ),
    );
    return Padding(padding: const EdgeInsets.fromLTRB(2, 2, 2, 4), child: field);
  }
}

class _DraftBoardItem {
  _DraftBoardItem({
    required this.id,
    required this.title,
    required this.paths,
    required this.acceptance,
    this.dependsOnPrev = false,
  });

  final String id;
  final TextEditingController title;
  final TextEditingController paths;
  final TextEditingController acceptance;
  bool dependsOnPrev;

  void dispose() {
    title.dispose();
    paths.dispose();
    acceptance.dispose();
  }
}

class _BoardMissionOptions extends StatelessWidget {
  const _BoardMissionOptions({
    required this.limit,
    required this.items,
    required this.onLimit,
    required this.onAddItem,
    required this.onRemoveItem,
    required this.onToggleDep,
  });

  final int limit;
  final List<_DraftBoardItem> items;
  final ValueChanged<int> onLimit;
  final VoidCallback onAddItem;
  final ValueChanged<int> onRemoveItem;
  final ValueChanged<int> onToggleDep;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.035) : Colors.black.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.paneBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.view_kanban_outlined, size: 15, color: c.accent),
              const SizedBox(width: 6),
              Text('看板协作工作项（${items.length}）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.text)),
              const SizedBox(width: 12),
              Text('预算', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
              IconAction(icon: Icons.remove_rounded, size: 22, iconSize: 13, onTap: limit > 2 ? () => onLimit(limit - 1) : null),
              Text('$limit', style: monoStyle(context, size: 12, weight: FontWeight.w600)),
              IconAction(icon: Icons.add_rounded, size: 22, iconSize: 13, onTap: limit < 30 ? () => onLimit(limit + 1) : null),
              const Spacer(),
              TextButton.icon(
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: items.length < 8 ? onAddItem : null,
                icon: const Icon(Icons.add_rounded, size: 15),
                label: const Text('新增子项', style: TextStyle(fontSize: 11.5)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (var i = 0; i < items.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Tag('#${i + 1}', mono: true, color: c.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: items[i].title,
                      style: TextStyle(fontSize: 12, color: c.text),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '工作项标题（如：修复解析）',
                        hintStyle: TextStyle(fontSize: 11.5, color: c.textTertiary),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 2,
                    child: TextField(
                      controller: items[i].paths,
                      style: monoStyle(context, size: 11, color: c.text),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '文件（逗号分隔）',
                        hintStyle: TextStyle(fontSize: 11, color: c.textTertiary),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 2,
                    child: TextField(
                      controller: items[i].acceptance,
                      style: monoStyle(context, size: 11, color: c.text),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '验收命令（如 pytest -q）',
                        hintStyle: TextStyle(fontSize: 11, color: c.textTertiary),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                  ),
                  if (i > 0) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message: items[i].dependsOnPrev ? '已设置依赖上一项（点击取消）' : '点击设为依赖上一项',
                      child: IconAction(
                        icon: items[i].dependsOnPrev ? Icons.link_rounded : Icons.link_off_rounded,
                        size: 24,
                        iconSize: 15,
                        color: items[i].dependsOnPrev ? c.warning : c.textTertiary,
                        onTap: () => onToggleDep(i),
                      ),
                    ),
                  ],
                  if (items.length > 1)
                    IconAction(
                      icon: Icons.close_rounded,
                      size: 22,
                      iconSize: 14,
                      tooltip: '移除工作项',
                      onTap: () => onRemoveItem(i),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _SendButton extends StatelessWidget {
  const _SendButton({
    required this.enabled,
    required this.sending,
    required this.mode,
    required this.compact,
    required this.onTap,
  });

  final bool enabled;
  final bool sending;
  final SendMode mode;

  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final isOrch = mode == SendMode.orchestrate;
    final isRelay = mode == SendMode.relay;
    final isDiscuss = mode == SendMode.discuss;
    final isBoard = mode == SendMode.board;
    final label = isOrch
        ? '交给指挥者'
        : (isBoard ? '下发看板任务' : (isRelay ? '开始接力' : (isDiscuss ? '开始讨论' : '发送')));
    final icon = isOrch
        ? Icons.hub_rounded
        : (isBoard
            ? Icons.view_kanban_rounded
            : (isRelay ? Icons.route_rounded : (isDiscuss ? Icons.groups_2_rounded : Icons.arrow_upward_rounded)));
    return Pressable(
      onTap: enabled ? onTap : null,
      pressScale: 0.86,
      tooltip: label,
      builder: (context, hi, pressed) => AnimatedContainer(
        duration: Motion.medium,
        curve: Motion.emphasized,
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: enabled
              ? LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color.lerp(c.accent, Colors.white, hi ? 0.22 : 0.12)!, c.accent],
                )
              : null,
          color: enabled ? null : (c.isDark ? Colors.white.withValues(alpha: 0.1) : Colors.black.withValues(alpha: 0.08)),
          boxShadow: enabled
              ? [BoxShadow(color: c.accent.withValues(alpha: hi ? 0.55 : 0.35), blurRadius: hi ? 14 : 8, offset: const Offset(0, 2))]
              : null,
        ),
        child: AnimatedSwitcher(
          duration: Motion.medium,
          transitionBuilder: (child, a) => RotationTransition(
            turns: Tween(begin: -0.2, end: 0.0).animate(a),
            child: ScaleTransition(scale: a, child: child),
          ),
          child: sending
              ? const Padding(
                  key: ValueKey('sending'),
                  padding: EdgeInsets.all(8),
                  child: OrbitSpinner(color: Colors.white),
                )
              : Icon(icon, key: ValueKey(mode), size: 18, color: enabled ? Colors.white : c.textTertiary),
        ),
      ),
    );
  }
}

class _AutocompleteTriggerButton extends StatelessWidget {
  const _AutocompleteTriggerButton({required this.ac, required this.onTap});
  final AutocompleteController ac;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final active = ac.enabled;
    final busy = ac.predicting;
    final dotColor = !ac.supported
        ? c.textTertiary
        : (!active ? c.textTertiary : (busy ? c.warning : (ac.hasSuggestion ? c.accent : c.success)));
    final tooltip = !ac.supported
        ? '输入补全（当前主机不支持）'
        : (active
            ? '输入补全设置 · ${ac.activeStyle.label} · ${ac.activeModel}（Ctrl+,）'
            : '输入补全已关闭（点击前往设置开启）');

    return Pressable(
      onTap: onTap,
      tooltip: tooltip,
      pressScale: 0.9,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          color: ac.hasSuggestion ? c.accentSoft : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Icon(
              Icons.auto_awesome_rounded,
              size: 17,
              color: active ? (ac.hasSuggestion ? c.accent : c.textSecondary) : c.textTertiary,
            ),
            Positioned(
              right: 5,
              top: 5,
              child: Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AutocompleteMicroBar extends StatelessWidget {
  const _AutocompleteMicroBar({
    required this.ac,
    required this.shortcuts,
    required this.compact,
    required this.onAcceptAll,
    required this.onAcceptWord,
    required this.onDismiss,
    required this.onCycleStyle,
    required this.onOpenSettings,
  });

  final AutocompleteController ac;
  final AutocompleteShortcuts shortcuts;
  final bool compact;
  final VoidCallback onAcceptAll;
  final VoidCallback onAcceptWord;
  final VoidCallback onDismiss;
  final VoidCallback onCycleStyle;
  final VoidCallback onOpenSettings;

  /// 补全开着（或刚出错）时状态行常驻；状态之间只换内容、不改高度，输入区不会随每次按键上下跳。
  static bool visibleFor(AutocompleteController ac) => ac.enabled || ac.lastError.isNotEmpty;
  static const double height = 22;

  @override
  Widget build(BuildContext context) {
    if (!visibleFor(ac)) return const SizedBox.shrink();
    final c = context.colors;
    final res = ac.current;
    final state = ac.lastError.isNotEmpty
        ? 'error'
        : (ac.hasSuggestion && res != null ? 'ghost' : (ac.predicting ? 'loading' : 'idle'));
    final small = TextStyle(fontSize: 11, color: c.textTertiary);
    final Widget left = switch (state) {
      'error' => Row(
          children: [
            Icon(Icons.error_outline_rounded, size: 13, color: c.danger),
            const SizedBox(width: 5),
            Flexible(
              child: FitText('补全失败：${ac.lastError}', style: TextStyle(fontSize: 11, color: c.danger)),
            ),
          ],
        ),
      'ghost' => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _KbdAction(kbd: shortcuts.acceptAll.display, label: '采纳', primary: true, onTap: onAcceptAll),
            if (!compact) ...[
              const SizedBox(width: 8),
              _KbdAction(kbd: shortcuts.acceptWord.display, label: '逐词', onTap: onAcceptWord),
              const SizedBox(width: 8),
              _KbdAction(kbd: 'Esc', label: '忽略', onTap: onDismiss),
            ],
          ],
        ),
      'loading' => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            PulseDot(color: c.accent, size: 6),
            const SizedBox(width: 4),
            Text('正在结合圆桌上下文预测…', style: small),
          ],
        ),
      _ => FitText(compact ? '停顿后给出补全' : 'Enter 发送 · Shift+Enter 换行 · 停顿后给出补全，${shortcuts.acceptAll.display} 采纳', style: small),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 5, 2, 0),
      child: SizedBox(
        height: height,
        child: Row(
          children: [
            Expanded(
              child: AnimatedSwitcher(
                duration: Motion.fast,
                layoutBuilder: (current, previous) =>
                    Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
                child: KeyedSubtree(key: ValueKey(state), child: left),
              ),
            ),
            if (state == 'ghost' && res != null && !compact) ...[
              const SizedBox(width: 8),
              FitText('${res.isFallback ? '本地兜底' : res.model}${res.latencyMs > 0 ? ' · ${res.latencyMs}ms' : ''}${res.fromCache ? ' · 缓存' : ''}', style: monoStyle(context, size: 10.5, color: c.textTertiary)),
            ],
            const SizedBox(width: 8),
            Pressable(
              onTap: onCycleStyle,
              tooltip: '补全风格：${ac.activeStyle.label}（${shortcuts.cycleStyle.display} 切换）',
              builder: (context, hi, _) => Text(
                ac.activeStyle.label,
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: hi ? c.text : c.accent),
              ),
            ),
            IconAction(
              icon: state == 'error' ? Icons.settings_outlined : Icons.tune_rounded,
              size: 20,
              iconSize: 13,
              tooltip: state == 'error' ? '检查补全设置' : '补全设置',
              onTap: onOpenSettings,
            ),
          ],
        ),
      ),
    );
  }
}

/// 起草期间只增不减的高度：行内灰字换行、输入法组字隐藏灰字时，输入框不再一伸一缩。
/// [resetKey] 变化（草稿发出或清空、换圆桌）时回到自然高度。多出的空白在下方，点击仍聚焦输入框。
class _StickyHeight extends SingleChildRenderObjectWidget {
  const _StickyHeight({required this.resetKey, required super.child});
  final Object resetKey;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderStickyHeight(resetKey);

  @override
  void updateRenderObject(BuildContext context, _RenderStickyHeight renderObject) {
    renderObject.resetKey = resetKey;
  }
}

class _RenderStickyHeight extends RenderProxyBox {
  _RenderStickyHeight(this._resetKey);

  Object _resetKey;
  double _tallest = 0;
  double? _layoutWidth;

  set resetKey(Object value) {
    if (value == _resetKey) return;
    _resetKey = value;
    _tallest = 0;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    // The tools move under the draft on a narrow screen. Do not keep the
    // extra line wraps measured at an intermediate width for the whole edit.
    if (_layoutWidth != constraints.maxWidth) {
      _layoutWidth = constraints.maxWidth;
      _tallest = 0;
    }
    child.layout(constraints, parentUsesSize: true);
    if (child.size.height > _tallest) _tallest = child.size.height;
    size = constraints.constrain(Size(child.size.width, _tallest));
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final natural = child?.getDryLayout(constraints) ?? constraints.smallest;
    return constraints.constrain(Size(natural.width, natural.height > _tallest ? natural.height : _tallest));
  }
}

class _KbdAction extends StatelessWidget {
  const _KbdAction({required this.kbd, required this.label, required this.onTap, this.primary = false});
  final String kbd;
  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      pressScale: 0.94,
      builder: (context, hi, _) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
            decoration: BoxDecoration(
              color: primary ? c.accentSoft : (hi ? c.hover : c.cardHigh),
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: primary ? c.accent.withValues(alpha: 0.45) : c.paneBorder),
            ),
            child: Text(
              kbd,
              style: monoStyle(context, size: 10, weight: FontWeight.w600, color: primary ? c.accent : c.textSecondary),
            ),
          ),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(fontSize: 11, color: primary ? c.text : c.textSecondary)),
        ],
      ),
    );
  }
}
