import 'models.dart';

/// 主机推送给客户端的事件。WebSocket 每帧形如 {seq, type, data}，seq 单调递增，
/// 断线重连时带上最后的 seq，服务端补发其后的事件。
sealed class BackendEvent {
  const BackendEvent();

  /// 事件所属的群；与群无关的事件（如成员状态）返回 null。
  String? get roomId => null;

  static BackendEvent? fromJson(Json frame) {
    final data = (frame['data'] as Map?)?.cast<String, Object?>() ?? const <String, Object?>{};
    switch (frame['type']) {
      case 'message.created':
        return MessageCreated(Message.fromJson(data));
      case 'message.delta':
        return MessageDelta(
          roomId: data['roomId'] as String,
          messageId: data['messageId'] as String,
          text: data['text'] as String? ?? '',
          thought: data['thought'] as String? ?? '',
        );
      case 'message.updated':
        return MessagePatched(
          roomId: data['roomId'] as String,
          messageId: data['messageId'] as String,
          state: MessageState.values.asNameMap()[data['state']],
          thinkingSeconds: (data['thinkingSeconds'] as num?)?.toInt(),
          toolCall: data['toolCall'] is Map ? ToolCall.fromJson((data['toolCall'] as Map).cast<String, Object?>()) : null,
          deliveries: (data['deliveries'] as Map?)?.map(
            (k, v) => MapEntry(k.toString(), DeliveryState.values.asNameMap()[v] ?? DeliveryState.queued),
          ),
          artifactIds: (data['artifactIds'] as List?)?.map((e) => e.toString()).toList(),
        );
      case 'member.updated':
        return MemberChanged(Member.fromJson(data));
      case 'room.updated':
        return RoomChanged(Room.fromJson(data));
      case 'task.updated':
        return TaskChanged(TaskInfo.fromJson(data));
      case 'artifact.created':
        return ArtifactAdded(Artifact.fromJson(data));
      case 'approval.requested':
        return ApprovalRequested(ApprovalRequest.fromJson(data));
      case 'approval.resolved':
        return ApprovalResolved(
          roomId: data['roomId'] as String,
          approvalId: data['approvalId'] as String,
          optionId: data['optionId'] as String,
        );
    }
    return null;
  }
}

final class MessageCreated extends BackendEvent {
  const MessageCreated(this.message);
  final Message message;
  @override
  String get roomId => message.roomId;
}

/// 流式文字。正式发送时才投递一次，所以 delta 只用于展示。
final class MessageDelta extends BackendEvent {
  const MessageDelta({required this.roomId, required this.messageId, this.text = '', this.thought = ''});
  @override
  final String roomId;
  final String messageId;
  final String text;
  final String thought;
}

final class MessagePatched extends BackendEvent {
  const MessagePatched({
    required this.roomId,
    required this.messageId,
    this.state,
    this.thinkingSeconds,
    this.toolCall,
    this.deliveries,
    this.artifactIds,
  });
  @override
  final String roomId;
  final String messageId;
  final MessageState? state;
  final int? thinkingSeconds;

  /// 按 id 插入或更新一条工具调用。
  final ToolCall? toolCall;

  /// 与现有投递状态合并。
  final Map<String, DeliveryState>? deliveries;
  final List<String>? artifactIds;
}

final class MemberChanged extends BackendEvent {
  const MemberChanged(this.member);
  final Member member;
}

final class RoomChanged extends BackendEvent {
  const RoomChanged(this.room);
  final Room room;
  @override
  String get roomId => room.id;
}

final class TaskChanged extends BackendEvent {
  const TaskChanged(this.task);
  final TaskInfo task;
  @override
  String get roomId => task.roomId;
}

final class ArtifactAdded extends BackendEvent {
  const ArtifactAdded(this.artifact);
  final Artifact artifact;
  @override
  String get roomId => artifact.roomId;
}

final class ApprovalRequested extends BackendEvent {
  const ApprovalRequested(this.approval);
  final ApprovalRequest approval;
  @override
  String get roomId => approval.roomId;
}

final class ApprovalResolved extends BackendEvent {
  const ApprovalResolved({required this.roomId, required this.approvalId, required this.optionId});
  @override
  final String roomId;
  final String approvalId;
  final String optionId;
}
