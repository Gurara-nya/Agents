import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/theme.dart';
import '../data/backend.dart';
import '../data/events.dart';
import '../data/models.dart';
import 'room_controller.dart';
import 'settings.dart';

enum ConnectionPhase { disconnected, connecting, connected }

enum ContextTab { task, artifacts, diff, approvals }

extension ContextTabLabel on ContextTab {
  String get label => switch (this) {
        ContextTab.task => '任务',
        ContextTab.artifacts => '产物',
        ContextTab.diff => '差异',
        ContextTab.approvals => '审批',
      };
}

/// 环境背景的情绪：成员越忙，流场越快，颜色取正在工作的成员。
@immutable
class AmbientMood {
  const AmbientMood(this.energy, this.colors);
  final double energy;
  final List<Color> colors;
  static const calm = AmbientMood(0.14, brandGradient);
}

/// 应用级状态：连接、项目 / 群选择、成员、跨群的待审批。
class AppController extends ChangeNotifier {
  AppController(this.settings) {
    settings.addListener(notifyListeners);
  }

  final AppSettings settings;

  RoomBackend? _backend;
  StreamSubscription<BackendEvent>? _sub;
  Timer? _pingTimer;
  Timer? _cleanupTimer;
  bool _disposed = false;

  ConnectionPhase phase = ConnectionPhase.disconnected;
  HostInfo? host;
  List<Project> projects = const [];
  String? projectId;
  String? roomId;

  final latency = ValueNotifier<int?>(null);
  final mood = ValueNotifier<AmbientMood>(AmbientMood.calm);
  final pendingApprovals = ValueNotifier<List<ApprovalRequest>>(const []);

  /// 群列表（未读、预览）变化时递增，侧栏单独监听，避免整页重建。
  final roomsTick = ValueNotifier<int>(0);

  /// 右栏状态：当前页签、是否展开；contextReveal 递增时窄屏跳到右栏页。
  final contextTab = ValueNotifier<ContextTab>(ContextTab.task);
  final contextOpen = ValueNotifier<bool>(true);
  final contextReveal = ValueNotifier<int>(0);

  final Map<String, ValueNotifier<Member>> _members = {};
  final Map<String, Room> _rooms = {};
  final Map<String, RoomController> _controllers = {};

  RoomBackend get backend => _backend!;
  bool get connected => phase == ConnectionPhase.connected;
  bool get isDemo => _backend?.isDemo ?? false;
  Project? get project => projects.where((p) => p.id == projectId).firstOrNull;
  Room? get room => roomId == null ? null : _rooms[roomId!];
  RoomController? get roomController => roomId == null ? null : _controllers[roomId!];
  Iterable<ValueNotifier<Member>> get members => _members.values;
  ValueNotifier<Member>? member(String id) => _members[id];
  List<Room> roomsOf(Project p) => [for (final r in p.rooms) _rooms[r.id] ?? r];
  Room? roomById(String id) => _rooms[id];
  String nameOf(String id) => id == userId ? '你' : (_members[id]?.value.name ?? id);

  /// 其他项目里的未读数，用于项目切换器上的小红点。
  int unreadElsewhere() {
    var n = 0;
    for (final p in projects) {
      if (p.id == projectId) continue;
      for (final r in p.rooms) {
        n += _rooms[r.id]?.unread ?? 0;
      }
    }
    return n;
  }

  Future<void> connect(RoomBackend backend, {void Function(ConnectStep step)? onStep}) async {
    phase = ConnectionPhase.connecting;
    notifyListeners();
    try {
      final info = await backend.connect(onStep: onStep);
      final ms = await backend.listMembers();
      final ps = await backend.listProjects();
      _backend = backend;
      host = info;
      _members.clear();
      for (final m in ms) {
        _members[m.id] = ValueNotifier(m);
      }
      _rooms.clear();
      for (final p in ps) {
        for (final r in p.rooms) {
          _rooms[r.id] = r;
        }
      }
      projects = ps;
      _sub = backend.events.listen(_onEvent);
      phase = ConnectionPhase.connected;
      projectId = ps.firstOrNull?.id;
      final first = project?.rooms.firstOrNull;
      if (first != null) selectRoom(first.id);
      _startPing();
      _recomputeMood();
      notifyListeners();
    } on Object {
      phase = ConnectionPhase.disconnected;
      _backend = null;
      notifyListeners();
      unawaited(backend.close());
      rethrow;
    }
  }

  Future<void> disconnect() async {
    _pingTimer?.cancel();
    _pingTimer = null;
    final sub = _sub;
    _sub = null;
    final b = _backend;
    _backend = null;
    // 工作区淡出期间旧组件还会引用这些控制器，等转场结束再释放。
    final old = List.of(_controllers.values);
    _controllers.clear();
    _cleanupTimer?.cancel();
    _cleanupTimer = Timer(const Duration(milliseconds: 800), () {
      _cleanupTimer = null;
      for (final c in old) {
        c.removeListener(_syncApprovals);
        c.dispose();
      }
    });
    _members.clear();
    _rooms.clear();
    projects = const [];
    projectId = null;
    roomId = null;
    host = null;
    latency.value = null;
    pendingApprovals.value = const [];
    mood.value = AmbientMood.calm;
    phase = ConnectionPhase.disconnected;
    if (!_disposed) notifyListeners();
    unawaited(sub?.cancel());
    await b?.close();
  }

  void selectProject(String id) {
    if (projectId == id) return;
    projectId = id;
    final first = project?.rooms.firstOrNull;
    if (first != null) {
      selectRoom(first.id);
    } else {
      roomId = null;
      notifyListeners();
    }
  }

  void selectRoom(String id) {
    final changed = roomId != id;
    roomId = id;
    _controllers.putIfAbsent(id, () {
      final c = RoomController(roomId: id, backend: backend);
      c.addListener(_syncApprovals);
      unawaited(c.load());
      return c;
    });
    final r = _rooms[id];
    if (r != null && r.unread > 0) {
      _rooms[id] = r.copyWith(unread: 0);
      roomsTick.value++;
    }
    unawaited(backend.markRead(id));
    if (changed) notifyListeners();
  }

  void showContext(ContextTab tab) {
    contextTab.value = tab;
    contextOpen.value = true;
    contextReveal.value++;
  }

  void openArtifact(String artifactId) {
    roomController?.selectedArtifact.value = artifactId;
    showContext(ContextTab.diff);
  }

  Future<void> resolveApproval(ApprovalRequest a, String optionId) => backend.resolveApproval(a.id, optionId);
  Future<void> cancelTurn(String memberId) => backend.cancelTurn(memberId);

  void _onEvent(BackendEvent e) {
    switch (e) {
      case MemberChanged(:final member):
        final n = _members[member.id];
        if (n == null) {
          _members[member.id] = ValueNotifier(member);
          notifyListeners();
        } else {
          n.value = member;
        }
        _recomputeMood();
      case RoomChanged(:final room):
        _rooms[room.id] = room.id == roomId ? room.copyWith(unread: 0) : room;
        roomsTick.value++;
      default:
        final rid = e.roomId;
        if (rid != null) _controllers[rid]?.apply(e);
    }
  }

  void _syncApprovals() {
    final next = [for (final c in _controllers.values) ...c.pending]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    final prev = pendingApprovals.value;
    final same = prev.length == next.length && [for (var i = 0; i < next.length; i++) prev[i].id == next[i].id].every((x) => x);
    if (!same) pendingApprovals.value = next;
  }

  void _recomputeMood() {
    final active = _members.values.map((n) => n.value).where((m) => m.status.isActive).toList();
    final busy = active.where((m) => m.status.isBusy).length;
    final waiting = active.any((m) => m.status == MemberStatus.awaitingApproval);
    final energy = (0.14 + busy * 0.3 + (waiting ? 0.08 : 0)).clamp(0.0, 1.0);
    final colors = active.isEmpty ? brandGradient : [for (final m in active) memberStyle(m.id).solid];
    mood.value = AmbientMood(energy, colors);
  }

  void _startPing() {
    _pingTimer?.cancel();
    Future<void> tick() async {
      final b = _backend;
      if (b == null) return;
      try {
        latency.value = await b.ping();
      } on Object {
        latency.value = null;
      }
    }

    unawaited(tick());
    _pingTimer = Timer.periodic(const Duration(seconds: 3), (_) => tick());
  }

  @override
  void dispose() {
    _disposed = true;
    _pingTimer?.cancel();
    _cleanupTimer?.cancel();
    for (final c in _controllers.values) {
      c.removeListener(_syncApprovals);
      c.dispose();
    }
    _controllers.clear();
    unawaited(_sub?.cancel());
    unawaited(_backend?.close());
    settings.removeListener(notifyListeners);
    super.dispose();
  }
}

/// 把 [AppController] 注入组件树。
class AppScope extends InheritedNotifier<AppController> {
  const AppScope({super.key, required AppController controller, required super.child}) : super(notifier: controller);

  static AppController of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;

  static AppController read(BuildContext context) => context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}
