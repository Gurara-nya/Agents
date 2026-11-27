import 'package:flutter/foundation.dart';

import '../core/format.dart';
import '../data/backend.dart';
import '../data/events.dart';
import '../data/models.dart';

/// 一个群的客户端状态：消息时间线、任务、产物、权限请求。
///
/// 每条消息各有一个 [ValueNotifier]，流式文字只重建那一条气泡；
/// 列表本身只在增删消息时通知。
class RoomController extends ChangeNotifier {
  RoomController({required this.roomId, required this.backend});

  final String roomId;
  final RoomBackend backend;

  bool loading = true;
  Object? error;
  TaskInfo? task;
  List<Artifact> artifacts = const [];
  List<ApprovalRequest> approvals = const [];

  final List<String> _order = [];
  final Map<String, ValueNotifier<Message>> _messages = {};
  final List<BackendEvent> _buffer = [];
  bool _disposed = false;

  /// 打开群之后新到的消息，用于入场动画。
  final Set<String> fresh = {};

  /// 输入框上方的“回复”引用条。
  final replyTo = ValueNotifier<Message?>(null);

  /// 跳转并高亮的消息 ID。
  final highlight = ValueNotifier<String?>(null);

  /// 右栏“差异”页正在查看的产物。
  final selectedArtifact = ValueNotifier<String?>(null);

  int get count => _order.length;

  /// 0 表示最新一条（聊天列表倒序排布）。
  ValueNotifier<Message> newest(int index) => _messages[_order[_order.length - 1 - index]]!;
  ValueNotifier<Message>? byId(String id) => _messages[id];
  int newestIndexOf(String id) {
    final i = _order.indexOf(id);
    return i < 0 ? -1 : _order.length - 1 - i;
  }

  Artifact? artifact(String? id) => id == null ? null : artifacts.where((a) => a.id == id).firstOrNull;
  List<ApprovalRequest> get pending => approvals.where((a) => a.isPending).toList();

  Future<void> load() async {
    loading = true;
    error = null;
    _notify();
    try {
      final snap = await backend.loadRoom(roomId);
      if (_disposed) return;
      for (final n in _messages.values) {
        n.dispose();
      }
      _order.clear();
      _messages.clear();
      for (final m in snap.messages) {
        _order.add(m.id);
        _messages[m.id] = ValueNotifier(m);
      }
      task = snap.task;
      artifacts = snap.artifacts;
      approvals = snap.approvals;
      selectedArtifact.value ??= artifacts.isEmpty ? null : artifacts.first.id;
      loading = false;
      final buffered = List.of(_buffer);
      _buffer.clear();
      buffered.forEach(_apply);
    } on Object catch (e) {
      if (_disposed) return;
      error = e;
      loading = false;
    }
    _notify();
  }

  void apply(BackendEvent e) {
    if (loading) {
      _buffer.add(e);
      return;
    }
    _apply(e);
  }

  void _apply(BackendEvent e) {
    switch (e) {
      case MessageCreated(:final message):
        final existing = _messages[message.id];
        if (existing != null) {
          existing.value = message;
          return;
        }
        _order.add(message.id);
        _messages[message.id] = ValueNotifier(message);
        fresh.add(message.id);
        if (message.artifactIds.isNotEmpty) selectedArtifact.value = message.artifactIds.first;
        _notify();
      case MessageDelta(:final messageId, :final text, :final thought):
        final n = _messages[messageId];
        if (n == null) return;
        n.value = n.value.copyWith(body: n.value.body + text, thoughts: n.value.thoughts + thought);
      case final MessagePatched p:
        final n = _messages[p.messageId];
        if (n == null) return;
        final m = n.value;
        var tools = m.toolCalls;
        final tc = p.toolCall;
        if (tc != null) {
          final i = tools.indexWhere((x) => x.id == tc.id);
          tools = i < 0 ? [...tools, tc] : [for (final x in tools) x.id == tc.id ? tc : x];
        }
        n.value = m.copyWith(
          state: p.state,
          thinkingSeconds: p.thinkingSeconds ?? m.thinkingSeconds,
          toolCalls: tools,
          deliveries: p.deliveries == null ? null : {...m.deliveries, ...p.deliveries!},
          artifactIds: p.artifactIds,
        );
      case TaskChanged(task: final t):
        task = t;
        _notify();
      case ArtifactAdded(:final artifact):
        artifacts = [...artifacts.where((a) => a.id != artifact.id), artifact];
        _notify();
      case ApprovalRequested(:final approval):
        approvals = [...approvals.where((a) => a.id != approval.id), approval];
        _notify();
      case ApprovalResolved(:final approvalId, :final optionId):
        approvals = [for (final a in approvals) a.id == approvalId ? a.resolve(optionId) : a];
        _notify();
      case MemberChanged():
      case RoomChanged():
        break;
    }
  }

  /// 发言。先在本地插入一条，服务端以 clientMessageId 作为消息 ID 回显后原地替换。
  Future<void> send({
    required String body,
    required SendMode mode,
    required List<String> recipients,
    int? handoffLimit,
    String? doneWhen,
  }) async {
    final req = SendMessageRequest(
      clientMessageId: newId('msg'),
      roomId: roomId,
      body: body,
      mode: mode,
      recipients: recipients,
      replyToId: replyTo.value?.id,
      handoffLimit: handoffLimit,
      doneWhen: doneWhen,
    );
    final wakes = mode != SendMode.group;
    final firstHop = mode == SendMode.relay ? recipients.take(1).toList() : recipients;
    _apply(MessageCreated(Message(
      id: req.clientMessageId,
      roomId: roomId,
      authorId: userId,
      to: wakes ? firstHop : const [],
      replyToId: req.replyToId,
      createdAt: DateTime.now(),
      body: body,
      deliveries: {if (wakes) for (final m in firstHop) m: DeliveryState.queued},
      meta: {'mode': mode.name},
    )));
    replyTo.value = null;
    await backend.sendMessage(req);
  }

  Future<void> relay(RelayCommand command) => backend.relayControl(roomId, command);

  void jumpTo(String messageId) {
    highlight.value = null;
    highlight.value = messageId;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final n in _messages.values) {
      n.dispose();
    }
    replyTo.dispose();
    highlight.dispose();
    selectedArtifact.dispose();
    super.dispose();
  }
}
