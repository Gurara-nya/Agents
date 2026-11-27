import 'events.dart';
import 'models.dart';

/// 连接过程的步骤，用于连接页的进度动画。
enum ConnectStep { resolve, handshake, pair, sync }

extension ConnectStepLabel on ConnectStep {
  String get label => switch (this) {
        ConnectStep.resolve => '解析地址',
        ConnectStep.handshake => '与主机握手',
        ConnectStep.pair => '校验设备',
        ConnectStep.sync => '同步群与成员',
      };
}

enum RelayCommand { pause, resume, stop }

class BackendException implements Exception {
  const BackendException(this.message, {this.status});
  final String message;
  final int? status;
  @override
  String toString() => message;
}

/// 客户端看到的“群服务”。主机上的 Python 服务实现它，客户端有两种实现：
///
/// * [MockBackend]：本地模拟，用于演示 UI 与动效，不需要主机。
/// * [RemoteBackend]：HTTPS + WebSocket，经中转服务器连到主机（接口占位，待联调）。
///
/// 接口契约见 docs/API.md。
abstract interface class RoomBackend {
  bool get isDemo;

  /// 主机推送的事件流（广播）。
  Stream<BackendEvent> get events;

  Future<HostInfo> connect({void Function(ConnectStep step)? onStep});
  Future<void> close();

  /// 往返延迟（毫秒）。
  Future<int> ping();

  Future<List<Member>> listMembers();
  Future<List<Project>> listProjects();
  Future<RoomSnapshot> loadRoom(String roomId);

  Future<void> sendMessage(SendMessageRequest request);
  Future<void> relayControl(String roomId, RelayCommand command);

  /// 单独取消某位成员正在执行的一轮。
  Future<void> cancelTurn(String memberId);
  Future<void> resolveApproval(String approvalId, String optionId);
  Future<void> markRead(String roomId);
}
