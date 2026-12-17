import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/diagnostics.dart';
import '../core/platform.dart';
import '../core/theme.dart';
import '../core/version.dart';
import '../data/backend.dart';
import '../data/events.dart';
import '../data/models.dart';
import '../data/remote_backend.dart';
import '../ui/windows/app_windows.dart';
import 'autocomplete_controller.dart';
import 'composer_draft.dart';
import 'room_controller.dart';
import 'settings.dart';
import 'update_controller.dart';

enum ConnectionPhase { disconnected, connecting, preparing, connected }

/// 右栏「协作面板」的页签。
enum ContextTab { board, progress, minutes, artifacts, approvals }

extension ContextTabLabel on ContextTab {
  String get label => switch (this) {
        ContextTab.board => '任务',
        ContextTab.progress => '进度',
        ContextTab.minutes => '纪要',
        ContextTab.artifacts => '产物',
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

/// 应用级状态：连接、项目（共享 Git）/ 多专题圆桌选择、成员、轻量书记员、跨群待审批与提问、LRU 房间缓存。
class AppController extends ChangeNotifier {
  AppController(this.settings) {
    settings.addListener(notifyListeners);
  }

  /// 检查更新与安装（版本清单和安装包在转发服务器上）。
  late final updates = UpdateController(settings: settings, backend: () => _backend);

  /// F8：房间控制器 LRU 缓存上限（当前活跃房间 + 最近 2 个房间）。
  static const int maxCachedRooms = 3;

  final AppSettings settings;
  final AutocompleteController autocomplete = AutocompleteController();

  RoomBackend? _backend;
  RoomBackend? _openingBackend;
  StreamSubscription<BackendEvent>? _sub;
  Timer? _pingTimer;
  Timer? _cleanupTimer;
  final List<RoomController> _pendingCleanup = [];
  bool _disposed = false;

  bool trySavedDeviceAtStartup = true;
  bool startDemoAtStartup = false;
  ConnectionPhase phase = ConnectionPhase.disconnected;
  HostInfo? host;
  HostCapabilities capabilities = const HostCapabilities();
  int _connSeq = 0;
  int _connectAttempt = 0;
  List<Project> projects = const [];
  String? projectId;
  String? roomId;
  bool restoredRoom = false;

  final latency = ValueNotifier<int?>(null);
  final roomTokens = ValueNotifier<int?>(null);
  Timer? _roomTokenRefresh;
  int _roomTokenGeneration = 0;
  bool _roomTokensDirty = false;
  bool _roomTokensFetching = false;

  void _resetRoomTokens() {
    _roomTokenGeneration++;
    _roomTokenRefresh?.cancel();
    _roomTokenRefresh = null;
    _roomTokensDirty = _roomTokensFetching = false;
    roomTokens.value = null;
  }

  void _refreshRoomTokens({bool immediate = false}) {
    final source = _backend;
    final rid = roomId;
    if (_disposed || source == null || rid == null || offline.value || !capabilities.roomTokenUsage) return;
    _roomTokensDirty = true;
    if (_roomTokenRefresh != null || _roomTokensFetching) return;
    final generation = _roomTokenGeneration;
    _roomTokenRefresh = Timer(immediate ? Duration.zero : const Duration(milliseconds: 700), () async {
      _roomTokenRefresh = null;
      _roomTokensDirty = false;
      _roomTokensFetching = true;
      try {
        final count = await source.roomTokens(rid);
        if (!_disposed && generation == _roomTokenGeneration && identical(_backend, source) && roomId == rid) {
          roomTokens.value = count;
        }
      } on Object catch (error) {
        if (!_disposed && generation == _roomTokenGeneration) DiagLog.record('room.tokens', error);
      } finally {
        if (!_disposed && generation == _roomTokenGeneration) {
          _roomTokensFetching = false;
          if (_roomTokensDirty) _refreshRoomTokens();
        }
      }
    });
  }

  /// 离线查看：连不上主机，界面显示本机缓存；后台按 2–30 秒的间隔重试，连上后自动刷新。
  final offline = ValueNotifier<bool>(false);
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  bool _reconnecting = false;
  int _pingFailures = 0;
  final mood = ValueNotifier<AmbientMood>(AmbientMood.calm);
  final pendingApprovals = ValueNotifier<List<ApprovalRequest>>(const []);
  final pendingQuestions = ValueNotifier<List<QuestionRequest>>(const []);
  final serverAttention = ValueNotifier<AttentionFeed?>(null);
  final hostHealth = ValueNotifier<HostHealth?>(null);
  final activeStreamingCount = ValueNotifier<int>(0);
  final scribe = ValueNotifier<ScribeInfo>(const ScribeInfo());

  /// 群列表（未读、预览、新建圆桌）或项目 Git 状态变化时递增。
  final roomsTick = ValueNotifier<int>(0);

  /// 席位审批规则变化时递增（供规则管理面板刷新）。
  final approvalRulesTick = ValueNotifier<int>(0);

  /// 0.8 协作资源（计划/审阅/记忆/主机配置/ACP/自动化）变化时递增。
  final collabTick = ValueNotifier<int>(0);

  /// 右栏「会议桌」状态：当前页签、是否展开；contextReveal 递增时窄屏跳到右栏页。
  /// 宽屏时左侧栏和右侧协作面板都可以收起（工具栏按钮 / Ctrl+B / Ctrl+Alt+B），状态会记住。
  final contextTab = ValueNotifier<ContextTab>(ContextTab.board);
  late final ValueNotifier<bool> contextOpen = ValueNotifier<bool>(settings.inspectorOpen)
    ..addListener(() => settings.rememberPanels(inspector: contextOpen.value));
  late final ValueNotifier<bool> sidebarOpen = ValueNotifier<bool>(settings.sidebarOpen)
    ..addListener(() => settings.rememberPanels(sidebar: sidebarOpen.value));
  final contextReveal = ValueNotifier<int>(0);

  /// 请当前圆桌的输入框在光标处插入一段文字（快速打开里的「插入到输入框」）；输入框处理后置回 null。
  final composerInsert = ValueNotifier<String?>(null);

  final Map<String, ValueNotifier<Member>> _members = {};
  final Map<String, Room> _rooms = {};
  final Map<String, RoomController> _controllers = {};
  final _drafts = <String, ComposerDraft>{};
  final List<String> _roomLru = [];

  final _hostApprovals = <String, ApprovalRequest>{};
  final _hostQuestions = <String, QuestionRequest>{};
  final _presence = <String, (int, Member)>{};

  /// 任一圆桌的成员状态变化时递增（侧栏用它刷新“工作中”指示）。
  final presenceTick = ValueNotifier<int>(0);

  int get cachedRoomCount => _controllers.length;

  /// F9：全局待处理注意力总数（优先使用 0.8 宿主 `GET /api/v1/attention`，老宿主回退本地聚合）。
  int get attentionCount {
    final feed = serverAttention.value;
    if (feed != null) {
      return showOrchestrator ? feed.counts.total : (feed.counts.total - feed.counts.orchestrator).clamp(0, feed.counts.total);
    }
    final rc = roomController;
    return pendingApprovals.value.length +
        pendingQuestions.value.length +
        (rc?.pendingPlans.length ?? 0) +
        (rc?.pendingMemoryProposals.length ?? 0) +
        (rc?.attentionMessages.length ?? 0);
  }

  /// 这张圆桌里是否有成员正在工作（思考、回复、执行工具、等待审批或排队）。
  bool roomActive(String rid) {
    final measured = _rooms[rid]?.active;
    if (offline.value) return false;
    if (measured != null) return measured;
    if (isDemo) return _controllers[rid]?.hasLocalWork ?? false;
    var known = false;
    for (final e in _presence.entries) {
      if (!e.key.startsWith('$rid/')) continue;
      known = true;
      if (e.value.$2.status.isActive) return true;
    }
    if (!known && rid == roomId) return _members.values.any((n) => n.value.status.isActive);
    return false;
  }

  final _scribes = <String, (int, ScribeInfo)>{};
  RemoteBackend? get remote => _backend is RemoteBackend ? _backend as RemoteBackend : null;

  void _presenceSnapshot(RoomSnapshot snap) {
    final current = _rooms[snap.room.id];
    if (current != null && snap.room.active != null && current.active != snap.room.active) {
      _rooms[snap.room.id] = current.copyWith(active: snap.room.active);
      roomsTick.value++;
    }
    for (final member in snap.members) {
      _remember(snap.room.id, member, snap.cursor);
    }
    final info = snap.scribe;
    if (info != null && (_scribes[snap.room.id]?.$1 ?? -1) <= snap.cursor) {
      _scribes[snap.room.id] = (snap.cursor, info);
      if (roomId == snap.room.id) scribe.value = info;
    }
    for (final q in snap.questions) {
      if (q.isPending) {
        _hostQuestions[q.id] = q;
      } else {
        _hostQuestions.remove(q.id);
      }
    }
    _syncAttention();
  }

  void _remember(String rid, Member member, int seq) {
    final key = '$rid/${member.id}';
    if ((_presence[key]?.$1 ?? -1) > seq) return;
    final profile = profiles.value.where((p) => p.id == member.id).firstOrNull;
    final incoming = int.tryParse(RegExp(r'^"profile-(\d+)"$').firstMatch(member.profileEtag ?? '')?.group(1) ?? '');
    if (profile != null && incoming != null && profile.revision > incoming) member = member.withProfile(profile);
    _presence[key] = (seq, member);
    final ws = member.workspace;
    if (ws != null && ws.roomId.isNotEmpty) _putWorkspace(ws);
    final n = _members[member.id];
    if (n == null) {
      _addMember(member);
    } else if (rid == roomId) {
      n.value = member;
    }
    presenceTick.value++;
  }

  // ---------------------------------------------------------------------------
  // 成员档案、圆桌名单与工作目录
  // ---------------------------------------------------------------------------

  /// 主机上的全部角色档案（含已归档）。打开邀请或档案管理时加载，档案事件到达时就地更新。
  final profiles = ValueNotifier<List<MemberProfile>>(const []);

  /// roomId → memberId → 工作目录。
  final Map<String, Map<String, MemberWorkspace>> _workspaces = {};

  /// 任一工作目录变化时递增（目录总览、成员详情据此刷新）。
  final workspacesTick = ValueNotifier<int>(0);

  MemberWorkspace? workspaceOf(String rid, String memberId) => _workspaces[rid]?[memberId];
  List<MemberWorkspace> workspacesOf(String rid) => [...?_workspaces[rid]?.values];

  void _putWorkspace(MemberWorkspace w) {
    if (w.roomId.isEmpty || w.memberId.isEmpty) return;
    (_workspaces[w.roomId] ??= {})[w.memberId] = w;
    workspacesTick.value++;
  }

  void _addMember(Member m) {
    registerMemberLook(m.id, name: m.name, color: m.color, builtin: m.builtin);
    final n = _members[m.id];
    if (n != null) {
      n.value = m;
      return;
    }
    _members[m.id] = ValueNotifier(m);
    if (!_disposed) notifyListeners();
  }

  /// 档案变化后更新成员的显示信息（名称、说明、颜色、默认模型）与档案列表。
  void _applyProfile(MemberProfile p) {
    registerMemberLook(p.id, name: p.name, color: p.color, builtin: p.builtin);
    _presence.updateAll((_, cached) =>
        cached.$2.id == p.id ? (cached.$1, cached.$2.withProfile(p)) : cached);
    final n = _members[p.id];
    if (n != null) {
      n.value = n.value.withProfile(p);
    } else if (!p.archived) {
      _members[p.id] = ValueNotifier(Member(
        id: p.id,
        name: p.name,
        vendor: p.vendor,
        model: p.model,
        description: p.description,
        color: p.color,
        builtin: p.builtin,
        defaultModel: p.model,
        profileEtag: p.etag,
      ));
    }
    final list = profiles.value;
    final i = list.indexWhere((x) => x.id == p.id);
    // 列表接口不带指令：保留已读到的指令，避免编辑框被清空。
    final merged = i >= 0 && p.instructions == null ? p.copyWith(instructions: list[i].instructions) : p;
    profiles.value = i < 0 ? [...list, merged] : [for (final x in list) x.id == p.id ? merged : x];
    presenceTick.value++;
    if (!_disposed) notifyListeners();
  }

  void _applyRoster(String rid, List<String> ids) {
    final r = _rooms[rid];
    if (r == null) return;
    if (r.memberIds.length == ids.length && r.memberIds.every(ids.contains)) return;
    _rooms[rid] = r.copyWith(memberIds: ids);
    _workspaces[rid]?.removeWhere((m, _) => m != scribeId && !ids.contains(m));
    roomsTick.value++;
    workspacesTick.value++;
    if (!_disposed) notifyListeners();
  }

  Future<List<MemberProfile>> loadProfiles() async {
    final list = await backend.listProfiles(includeArchived: true);
    final known = {for (final p in profiles.value) p.id: p};
    profiles.value = [
      for (final p in list)
        p.instructions == null && known[p.id]?.instructions != null
            ? p.copyWith(instructions: known[p.id]!.instructions)
            : p,
    ];
    for (final p in list) {
      registerMemberLook(p.id, name: p.name, color: p.color, builtin: p.builtin);
      final n = _members[p.id];
      if (n != null) n.value = n.value.withProfile(p);
    }
    return profiles.value;
  }

  /// 读取单个档案（含每轮指令与最新 ETag），编辑前调用。
  Future<MemberProfile> fetchProfile(String memberId) async {
    final p = await backend.getProfile(memberId);
    _applyProfile(p);
    return p;
  }

  Future<MemberProfile> createProfile(ProfileDraft draft) async {
    final p = await backend.createProfile(draft);
    _applyProfile(p);
    return p;
  }

  /// 修改档案；412 时重新读取最新版本后抛出，界面提示“已被其他设备修改”。
  Future<MemberProfile> updateProfile(MemberProfile base, Json patch) async {
    if (patch.isEmpty) return base;
    try {
      final p = await backend.updateProfile(base.id, patch, etag: base.etag);
      final merged = p.instructions == null && base.instructions != null && !patch.containsKey('instructions')
          ? p.copyWith(instructions: base.instructions)
          : p;
      _applyProfile(merged);
      return merged;
    } on BackendException catch (e) {
      if (e.conflict) {
        unawaited(fetchProfile(base.id).then((_) {}, onError: (Object err) => DiagLog.record('profile.refresh', err)));
      }
      rethrow;
    }
  }

  Future<ModelCatalog> modelCatalog(Vendor vendor, {bool refresh = false}) =>
      backend.modelCatalog(vendor, refresh: refresh);

  Future<List<MemberWorkspace>> loadWorkspaces([String? rid]) async {
    final id = rid ?? roomId;
    if (id == null) return const [];
    final list = await backend.roomWorkspaces(id);
    _workspaces[id] = {for (final w in list) w.memberId: w};
    workspacesTick.value++;
    return list;
  }

  Future<MemberWorkspace> refreshWorkspace(String memberId, [String? rid]) async {
    final w = await backend.memberWorkspace(rid ?? roomId!, memberId);
    _putWorkspace(w);
    return w;
  }

  Future<MemberWorkspace> verifyWorkspace(String memberId, [String? rid]) async {
    final w = await backend.verifyWorkspace(rid ?? roomId!, memberId);
    _putWorkspace(w);
    return w;
  }

  /// F7：批量核对本桌全部成员工作目录（支持 `workspaces.batchVerify` 时一次请求完成）。
  Future<List<MemberWorkspace>> verifyAllWorkspaces([String? rid]) async {
    final id = rid ?? roomId;
    if (id == null) return const [];
    if (capabilities.workspacesBatchVerify) {
      final list = await backend.verifyRoomWorkspaces(id);
      for (final w in list) {
        _putWorkspace(w);
      }
      return list;
    }
    final out = <MemberWorkspace>[];
    for (final w in workspacesOf(id)) {
      if (!w.bound) continue;
      out.add(await verifyWorkspace(w.memberId, id));
    }
    return out;
  }

  /// 换目录。成员已有原生会话时须 newSession=true，否则抛出 code=session_rebind_required。
  Future<MemberWorkspace> setWorkspace(
    String memberId,
    WorkspaceTarget target, {
    bool newSession = false,
    String? rid,
  }) async {
    final targetRoom = rid ?? roomId!;
    final cur = workspaceOf(targetRoom, memberId) ?? await refreshWorkspace(memberId, targetRoom);
    try {
      final w = await backend.setWorkspace(targetRoom, memberId, target, etag: cur.etag, newSession: newSession);
      _putWorkspace(w);
      return w;
    } on BackendException catch (e) {
      if (e.conflict) await refreshWorkspace(memberId, targetRoom);
      rethrow;
    }
  }

  Future<List<PastSession>> pastSessions(String memberId, [String? rid]) =>
      backend.pastSessions(rid ?? roomId!, memberId);

  /// F7：恢复因换目录留存的历史原生会话。
  Future<MemberWorkspace> restorePastSession(String memberId, String sessionId, [String? rid]) async {
    final targetRoom = rid ?? roomId!;
    final cur = workspaceOf(targetRoom, memberId) ?? await refreshWorkspace(memberId, targetRoom);
    try {
      final w = await backend.restorePastSession(targetRoom, memberId, sessionId, etag: cur.etag);
      _putWorkspace(w);
      return w;
    } on BackendException catch (e) {
      if (e.conflict) await refreshWorkspace(memberId, targetRoom);
      rethrow;
    }
  }

  /// 邀请已有角色，或新建并邀请；工作目录为空时用圆桌项目根目录。
  Future<Member> inviteMember({String? memberId, ProfileDraft? profile, WorkspaceTarget? workspace}) async {
    final rid = roomId!;
    final m = await backend.inviteMember(rid, memberId: memberId, profile: profile, workspace: workspace);
    _addMember(m);
    final ws = m.workspace;
    if (ws != null) _putWorkspace(ws);
    final r = _rooms[rid];
    if (r != null && !r.memberIds.contains(m.id)) _applyRoster(rid, [...r.memberIds, m.id]);
    if (profile != null || profiles.value.isNotEmpty) {
      unawaited(loadProfiles().then((_) {}, onError: (Object err) => DiagLog.record('profile.reload', err)));
    }
    return m;
  }

  /// 移出圆桌：公开消息与历史回合保留，重新加入可续接原会话。
  Future<void> removeMember(String memberId, [String? rid]) async {
    final targetRoom = rid ?? roomId!;
    final ws = workspaceOf(targetRoom, memberId) ?? await refreshWorkspace(memberId, targetRoom);
    try {
      await backend.removeMember(targetRoom, memberId, etag: ws.etag);
    } on BackendException catch (e) {
      if (e.conflict) await refreshWorkspace(memberId, targetRoom);
      rethrow;
    }
    final r = _rooms[targetRoom];
    if (r != null) _applyRoster(targetRoom, [for (final id in r.memberIds) if (id != memberId) id]);
  }

  /// 成员运行设置：roomId/memberId → 设置。
  final Map<String, AgentSettings> _agentSettings = {};
  AgentSettings? agentSettingsOf(String rid, String memberId) => _agentSettings['$rid/$memberId'];

  Future<AgentSettings> loadAgentSettings(String memberId, [String? rid]) async {
    final id = rid ?? roomId!;
    final s = await backend.agentSettings(id, memberId);
    _agentSettings['$id/$memberId'] = s;
    workspacesTick.value++;
    return s;
  }

  /// 应用运行设置；412 时重新读取后抛出。成功后刷新成员（模型可能已换）。
  Future<AgentSettings> updateAgentSettings(String memberId, Json patch, {String? etag, String? rid}) async {
    final targetRoom = rid ?? roomId!;
    final cur = agentSettingsOf(targetRoom, memberId) ?? await loadAgentSettings(memberId, targetRoom);
    try {
      final s = await backend.updateAgentSettings(targetRoom, memberId, patch, etag: etag ?? cur.etag);
      _agentSettings['$targetRoom/$memberId'] = s;
      workspacesTick.value++;
      final n = _members[memberId];
      if (n != null && s.model.isNotEmpty && s.model != n.value.model) {
        n.value = n.value.copyWith(model: s.model, modelVerified: false);
      }
      return s;
    } on BackendException catch (e) {
      if (e.conflict) await loadAgentSettings(memberId, targetRoom);
      rethrow;
    }
  }

  Future<AgentOptions> agentOptions(Vendor vendor, String model, {bool refresh = false, String? vendorId}) =>
      backend.agentOptions(vendor, model, refresh: refresh, vendorId: vendorId);

  /// 项目内目录（目录选择器；F7 支持传 `type: 'directory'` 只列子目录）。
  Future<DirListing> listDirectory(String projectId, String path, {int offset = 0, String? type}) =>
      backend.listDirectory(projectId, path, offset: offset, type: type);

  /// 能按名称模糊搜索项目文件（主机 1.9 起；演示模式也有）。
  bool get canSearchFiles => isDemo || capabilities.filesSearch;
  Future<String> makeDirectory(String projectId, String path) => backend.makeDirectory(projectId, path);

  /// 能在这台设备上浏览主机的文件夹（手机、远程电脑选择项目 / 工作目录）。
  bool get canBrowseHost => isDemo || capabilities.hostDirectories;

  Future<HostDirListing> browseHostDirectories(String? path, {bool hidden = false}) =>
      backend.browseHostDirectories(path, hidden: hidden);

  void registerProject(Project p) {
    projects = [...projects.where((v) => v.id != p.id), p];
    for (final r in p.rooms) {
      _rooms[r.id] = r;
    }
    roomsTick.value++;
    notifyListeners();
  }

  /// 打开主机上已有的目录 / Git 项目，注册并自动切换进入。
  Future<Project> openProject(String path, {String? name}) async {
    final p = await backend.openProject(path, name: name);
    registerProject(p);
    selectProject(p.id);
    return p;
  }

  /// 把主机上的一个 Git 目录登记为项目，但不切换当前项目（给成员选工作目录时用）。
  Future<Project> registerHostFolder(String path) async {
    final p = await backend.openProject(path);
    registerProject(p);
    return p;
  }

  /// 新建并初始化 Git 项目，注册并自动切换进入。
  Future<({Project project, bool initialized})> initProject({
    String? name,
    String? path,
    String initialBranch = 'main',
    bool allowNonEmpty = false,
  }) async {
    final res = await backend.initProject(
      name: name,
      path: path,
      initialBranch: initialBranch,
      allowNonEmpty: allowNonEmpty,
    );
    registerProject(res.project);
    selectProject(res.project.id);
    return res;
  }

  RoomBackend get backend => _backend!;
  bool get connected => phase == ConnectionPhase.connected;
  bool get isDemo => _backend?.isDemo ?? false;
  String get connectionKey => '${isDemo ? 'demo' : (remote?.base.toString() ?? 'none')}#$_connSeq';
  String composerPrefsKey(String rid) => '${isDemo ? 'demo' : (remote?.base ?? settings.serverUrl)}/$rid';

  bool hasFeature(String feature) => capabilities.has(feature);
  bool get sharedWrites => capabilities.sharedWrites;
  // 手机永远不和主机在同一台设备上：用数据线转发时地址虽然也是 127.0.0.1，文件仍在电脑上。
  bool get isLocalHost => isDemo || (!NativePlatform.isWeb && !isPhone && (remote?.isLoopback ?? false));

  /// 仅当连接的是本机回环宿主（非远程/反代）时，才展示“打开文件所在位置”。
  /// 优先走宿主 `files.revealLocal` 接口；若运行中的本机 Windows 宿主尚未升级该接口，回退原生资源管理器定位。
  bool get canRevealLocalFiles =>
      isDemo || (isLocalHost && (capabilities.localClient != false) && (capabilities.revealLocal || NativePlatform.isWindows));
  Project? get project => projects.where((p) => p.id == projectId).firstOrNull;
  Room? get room => roomId == null ? null : _rooms[roomId!];
  RoomController? get roomController => roomId == null ? null : _controllers[roomId!];
  Iterable<ValueNotifier<Member>> get members => _members.values;
  ValueNotifier<Member>? member(String id) => _members[id];
  List<Room> roomsOf(Project p) => [for (final r in p.rooms) _rooms[r.id] ?? r];
  Room? roomById(String id) => _rooms[id];
  String nameOf(String id) => id == userId
      ? '你'
      : (id == scribeId
          ? '轻量书记员'
          : (id == orchestratorId ? '指挥者' : (_members[id]?.value.name ?? id)));

  /// 按圆桌在内存中记住当前视图（导航状态，不写入持久化偏好）。
  final Map<String, ChatLayout> _roomLayouts = {};
  final layoutTick = ValueNotifier<int>(0);

  bool get showOrchestrator => orchestratorUiEnabled && (capabilities.orchestratorV1 || isDemo);

  ChatLayout layoutForRoom(String? rid) {
    final layout = (rid == null ? null : _roomLayouts[rid]) ?? settings.chatLayout;
    return !showOrchestrator && layout == ChatLayout.orchestrator ? ChatLayout.timeline : layout;
  }

  void setRoomLayout(String rid, ChatLayout layout) {
    if (!showOrchestrator && layout == ChatLayout.orchestrator) return;
    if (_roomLayouts[rid] == layout) return;
    _roomLayouts[rid] = layout;
    layoutTick.value++;
  }

  /// 按圆桌在内存中记住上次发言方式（首次默认“对话” SendMode.direct）。
  final Map<String, SendMode> _roomSendModes = {};
  SendMode sendModeForRoom(String rid) {
    final mode = _roomSendModes[rid] ?? SendMode.direct;
    return !showOrchestrator && mode.isOrchestrate ? SendMode.direct : mode;
  }
  void rememberRoomSendMode(String rid, SendMode mode) {
    if (!showOrchestrator && mode.isOrchestrate) return;
    _roomSendModes[rid] = mode;
  }

  /// 主机级每圆桌并发 Run 上限（默认 1，最大 3，由主机设置同步）。
  final hostMaxActiveRunsPerRoom = ValueNotifier<int>(1);
  final hostSettingsDoc = ValueNotifier<HostSettingsDoc?>(null);

  void _applyHostSettings(HostSettingsDoc settings) {
    if (settings.revision < (hostSettingsDoc.value?.revision ?? 0)) return;
    if (hostSettingsDoc.value?.ultraMode != settings.ultraMode) {
      _agentSettings.clear();
      workspacesTick.value++;
    }
    hostSettingsDoc.value = settings;
    hostMaxActiveRunsPerRoom.value = settings.orchestrator?.maxActiveRunsPerRoom ?? 1;
  }

  Future<void> setUltraMode(bool enabled) async {
    final source = _backend;
    if (source == null || !capabilities.hostUltraMode || offline.value) {
      throw const BackendException('当前主机不可更新 Ultra 设置');
    }
    final original = hostSettingsDoc.value ?? await source.hostSettings();
    if (_disposed || !identical(_backend, source)) return;
    try {
      final saved = await source.patchHostSettings({'ultraMode': enabled}, etag: original.etag);
      if (!_disposed && identical(_backend, source)) _applyHostSettings(saved);
    } on BackendException catch (error) {
      if (error.conflict && !_disposed && identical(_backend, source)) {
        await refreshHostOrchestratorLimit();
      }
      rethrow;
    }
  }

  Future<void> refreshHostOrchestratorLimit() async {
    if (_disposed || _backend == null || (!capabilities.hostSettings && !isDemo)) return;
    final source = backend;
    try {
      final hs = await source.hostSettings();
      if (!_disposed && identical(_backend, source)) _applyHostSettings(hs);
    } on Object catch (e) {
      DiagLog.record('host.orchLimit', e);
    }
  }

  /// 一键跳转至指定圆桌（及可选 Run）的全画布「指挥台」（不修改默认视图偏好）。
  void openOrchestratorConsole({String? targetRoomId, String? runId}) {
    if (!showOrchestrator) return;
    final rid = targetRoomId ?? roomId;
    if (rid != null && rid != roomId && _rooms.containsKey(rid)) {
      final p = projects.where((proj) => proj.rooms.any((r) => r.id == rid)).firstOrNull;
      if (p != null) projectId = p.id;
      selectRoom(rid);
    }
    final activeRid = roomId;
    if (activeRid != null) {
      setRoomLayout(activeRid, ChatLayout.orchestrator);
    }
    if (runId != null) {
      unawaited(roomController?.selectRun(runId));
    }
  }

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

  Future<void> connect(RoomBackend backend, {
    void Function(ConnectStep step)? onStep,
    Future<void> Function()? beforeEnteringWorkspace,
  }) async {
    final cleanup = _backend == null && _openingBackend == null ? null : disconnect();
    final attempt = ++_connectAttempt;
    if (cleanup != null) await cleanup;
    if (_disposed || attempt != _connectAttempt) {
      await backend.close();
      return;
    }
    var adopted = false;
    _openingBackend = backend;
    phase = ConnectionPhase.connecting;
    notifyListeners();
    try {
      final info = await backend.connect(onStep: (step) {
        if (!_disposed && attempt == _connectAttempt) onStep?.call(step);
      });
      if (_disposed || attempt != _connectAttempt) return;
      HostCapabilities caps = const HostCapabilities();
      try {
        caps = await backend.capabilities();
      } on Object catch (e) {
        DiagLog.record('connect.capabilities', e);
        caps = const HostCapabilities();
      }
      if (_disposed || attempt != _connectAttempt) return;
      final ms = await backend.listMembers();
      final ps = await backend.listProjects();
      if (_disposed || attempt != _connectAttempt) return;
      _connSeq++;
      _backend = backend;
      _openingBackend = null;
      adopted = true;
      host = info;
      capabilities = caps;
      for (final n in _members.values) {
        n.dispose();
      }
      _members.clear();
      for (final m in ms) {
        registerMemberLook(m.id, name: m.name, color: m.color, builtin: m.builtin);
        _members[m.id] = ValueNotifier(m);
      }
      _rooms.clear();
      _roomLayouts.clear();
      _roomSendModes.clear();
      hostMaxActiveRunsPerRoom.value = 1;
      hostSettingsDoc.value = null;
      for (final p in ps) {
        for (final r in p.rooms) {
          _rooms[r.id] = r;
        }
      }
      projects = ps;
      _sub = backend.events.listen(_onEvent, onError: (Object err) => DiagLog.record('ws.events', err));
      if (backend is RemoteBackend) {
        backend.useLiveMessageEvents = caps.messageEventsLive;
        settings.rememberConnection(
          url: backend.base.toString(),
          name: backend.label,
          hostName: info.name,
          hostVersion: info.version,
          relayFingerprint: backend.relayPin,
        );
        _hostApprovals.clear();
        for (final a in backend.initialApprovals) {
          _hostApprovals[a.id] = a;
        }
        _syncAttention();
        backend.startEvents();
      }
      final first = _restoreWorkspace();
      if (beforeEnteringWorkspace == null) phase = ConnectionPhase.connected;
      final ready = first == null ? null : selectRoom(first.id);
      autocomplete.attach(backend);
      if (caps.attention) unawaited(refreshAttention());
      if (caps.hostHealth) unawaited(refreshHostHealth());
      if (caps.hostSettings || backend.isDemo) unawaited(refreshHostOrchestratorLimit());
      if (beforeEnteringWorkspace != null) {
        if (ready != null) await ready;
        if (_disposed || attempt != _connectAttempt) return;
        final error = roomController?.error;
        if (error is BackendException && error.status == 401) throw error;
        phase = ConnectionPhase.preparing;
        notifyListeners();
        await beforeEnteringWorkspace();
        if (_disposed || attempt != _connectAttempt) return;
      }
      phase = ConnectionPhase.connected;
      _startPing();
      _recomputeMood();
      // 连上主机后才知道去哪里检查更新（主机连着的转发服务器）：到时间了就查一次。
      final checked = updates.lastCheck;
      if (!NativePlatform.isWeb && backend is RemoteBackend &&
          settings.autoCheckUpdates &&
          (checked == null || DateTime.now().difference(checked) > UpdateController.checkEvery)) {
        unawaited(updates.check(quiet: true));
      }
      DiagLog.info('connect', 'connected to ${info.name} (${info.version}), features=${caps.features.length}');
      notifyListeners();
    } on Object catch (e) {
      DiagLog.record('connect', e);
      if (_disposed || attempt != _connectAttempt) return;
      if (adopted) {
        await disconnect();
        rethrow;
      }
      phase = ConnectionPhase.disconnected;
      _openingBackend = null;
      _backend = null;
      notifyListeners();
      unawaited(backend.close());
      rethrow;
    }
  }

  /// 连不上主机时用本机缓存进入工作区（离线查看）；这台主机没有缓存时返回 false。
  /// 之后在后台不断重试，连上后自动刷新群列表和当前圆桌。
  Future<bool> connectOffline(RemoteBackend backend) async {
    final cleanup = _backend == null && _openingBackend == null ? null : disconnect();
    final attempt = ++_connectAttempt;
    if (cleanup != null) await cleanup;
    if (_disposed || attempt != _connectAttempt) {
      await backend.close();
      return false;
    }
    final HostInfo? info;
    final HostCapabilities caps;
    final List<Member> ms;
    final List<Project> ps;
    try {
      info = await backend.connectOffline();
      if (info == null) {
        await backend.close();
        return false;
      }
      caps = await backend.capabilities();
      ms = await backend.listMembers();
      ps = await backend.listProjects();
    } on Object catch (e) {
      DiagLog.record('connect.offline', e);
      await backend.close();
      return false;
    }
    if (_disposed || attempt != _connectAttempt) {
      await backend.close();
      return false;
    }
    _connSeq++;
    _backend = backend;
    host = info;
    capabilities = caps;
    for (final n in _members.values) {
      n.dispose();
    }
    _members.clear();
    for (final m in ms) {
      registerMemberLook(m.id, name: m.name, color: m.color, builtin: m.builtin);
      _members[m.id] = ValueNotifier(m);
    }
    _rooms.clear();
    _roomLayouts.clear();
    _roomSendModes.clear();
    for (final p in ps) {
      for (final r in p.rooms) {
        _rooms[r.id] = r;
      }
    }
    projects = ps;
    _sub = backend.events.listen(_onEvent, onError: (Object err) => DiagLog.record('ws.events', err));
    backend.useLiveMessageEvents = caps.messageEventsLive;
    _hostApprovals.clear();
    for (final a in backend.initialApprovals) {
      _hostApprovals[a.id] = a;
    }
    _syncAttention();
    final first = _restoreWorkspace();
    phase = ConnectionPhase.connected;
    _enterOffline();
    if (first != null) unawaited(selectRoom(first.id));
    _recomputeMood();
    DiagLog.info('connect', 'offline view of ${info.name} from the local cache');
    notifyListeners();
    return true;
  }

  void _enterOffline() {
    final b = _backend;
    if (b is RemoteBackend) b.offline = true;
    latency.value = null;
    offline.value = true;
    _reconnectAttempt = 0;
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    _reconnectTimer?.cancel();
    const delays = [2, 4, 8, 15, 30];
    final seconds = delays[math.min(_reconnectAttempt, delays.length - 1)];
    _reconnectTimer = Timer(Duration(seconds: seconds), () => unawaited(reconnectNow()));
  }

  /// 离线时立刻试一次连上主机（离线提示上的「重试」也调它）。连上返回 true。
  Future<bool> reconnectNow() async {
    final b = _backend;
    if (b is! RemoteBackend || !offline.value || _reconnecting) return false;
    _reconnecting = true;
    _reconnectTimer?.cancel();
    try {
      final boot = await b.goOnline();
      if (_disposed || !identical(_backend, b)) return false;
      _reconnectAttempt = 0;
      _pingFailures = 0;
      offline.value = false;
      for (final m in (boot['members'] as List? ?? const [])) {
        if (m is! Map) continue;
        final member = Member.fromJson(m.cast<String, Object?>());
        registerMemberLook(member.id, name: member.name, color: member.color, builtin: member.builtin);
        final known = _members[member.id];
        if (known != null) {
          known.value = member;
        } else {
          _members[member.id] = ValueNotifier(member);
        }
      }
      // 和主机要求重新同步时一样：刷新群列表、审批，重载当前圆桌。
      _onEvent(HostReset(boot));
      autocomplete.attach(b);
      if (capabilities.attention) unawaited(refreshAttention());
      if (capabilities.hostHealth) unawaited(refreshHostHealth());
      _startPing();
      DiagLog.info('connect', 'back online');
      notifyListeners();
      return true;
    } on Object catch (e) {
      DiagLog.record('reconnect', e);
      if (_disposed || !identical(_backend, b)) return false;
      if (e is BackendException && e.status == 401) {
        // 主机不再认这台设备：回到连接页重新配对。
        trySavedDeviceAtStartup = false;
        unawaited(disconnect());
        return false;
      }
      _reconnectAttempt++;
      _scheduleReconnect();
      return false;
    } finally {
      _reconnecting = false;
    }
  }

  /// F4：忘记此设备（注销后端设备配对并清除本地凭据）然后断开。
  Future<void> forgetDevice() async {
    final b = _backend;
    if (b != null) {
      try {
        await b.forgetDevice();
      } on Object catch (e) {
        DiagLog.record('device.forget', e);
      }
    }
    trySavedDeviceAtStartup = false;
    await disconnect();
  }

  Future<void> disconnect() async {
    _connectAttempt++;
    _resetRoomTokens();
    AppWindows.instance.closeForConnection(connectionKey);
    _pingTimer?.cancel();
    _pingTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _pingFailures = 0;
    offline.value = false;
    final sub = _sub;
    _sub = null;
    final b = _backend ?? _openingBackend;
    _openingBackend = null;
    _backend = null;
    capabilities = const HostCapabilities();
    autocomplete.detach();
    final old = List.of(_controllers.values);
    for (final room in old) {
      room.invalidateLoad();
    }
    _controllers.clear();
    _drafts.clear();
    _roomLru.clear();
    _pendingCleanup.addAll(old);
    _cleanupTimer?.cancel();
    _cleanupTimer = Timer(const Duration(milliseconds: 800), _flushPendingCleanup);
    for (final n in _members.values) {
      n.dispose();
    }
    _members.clear();
    _workspaces.clear();
    profiles.value = const [];
    _presence.clear();
    _scribes.clear();
    _hostApprovals.clear();
    _hostQuestions.clear();
    _rooms.clear();
    _roomLayouts.clear();
    _roomSendModes.clear();
    hostMaxActiveRunsPerRoom.value = 1;
    hostSettingsDoc.value = null;
    projects = const [];
    projectId = null;
    roomId = null;
    restoredRoom = false;
    host = null;
    latency.value = null;
    pendingApprovals.value = const [];
    pendingQuestions.value = const [];
    serverAttention.value = null;
    hostHealth.value = null;
    activeStreamingCount.value = 0;
    mood.value = AmbientMood.calm;
    scribe.value = const ScribeInfo();
    phase = ConnectionPhase.disconnected;
    if (!_disposed) notifyListeners();
    unawaited(sub?.cancel());
    await b?.close();
  }

  String get _workspaceHost => isDemo ? 'demo' : (remote?.base.toString() ?? settings.serverUrl);

  Room? _restoreWorkspace() {
    final preferred = settings.lastProject(_workspaceHost);
    projectId = (projects.where((p) => p.id == preferred).firstOrNull ??
            projects.where((p) => p.rooms.isNotEmpty).firstOrNull ??
            projects.firstOrNull)?.id;
    final rooms = project?.rooms ?? const <Room>[];
    final saved = projectId == null ? null : settings.lastRoom(_workspaceHost, projectId!);
    final matching = rooms.where((r) => r.id == saved).firstOrNull;
    restoredRoom = matching != null;
    return matching ?? rooms.firstOrNull;
  }

  int activeRoomCount(Project project) => project.rooms.where((room) => roomActive(room.id)).length;

  void selectProject(String id) {
    if (projectId == id) return;
    projectId = id;
    final rooms = project?.rooms ?? const <Room>[];
    final first = rooms.where((room) => room.id == settings.lastRoom(_workspaceHost, id)).firstOrNull ??
        rooms.where((room) => roomActive(room.id)).firstOrNull ??
        rooms.firstOrNull;
    if (first != null) {
      selectRoom(first.id);
    } else {
      roomId = null;
      if (project != null && !offline.value) settings.rememberWorkspace(_workspaceHost, id, null);
      _resetRoomTokens();
      notifyListeners();
    }
  }

  void _flushPendingCleanup() {
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    if (_pendingCleanup.isEmpty) return;
    final list = List.of(_pendingCleanup);
    _pendingCleanup.clear();
    for (final c in list) {
      c.removeListener(_syncAttention);
      c.dispose();
    }
  }

  Future<void> selectRoom(String id, {bool syncProject = false}) {
    if (syncProject) {
      final owner = projects.where((p) => p.rooms.any((r) => r.id == id)).firstOrNull;
      if (owner != null) projectId = owner.id;
    }
    final changed = roomId != id;
    roomId = id;
    if (_rooms[id] case final target?) {
      if (target.projectId.isNotEmpty) projectId = target.projectId;
      if (projectId != null) settings.rememberWorkspace(_workspaceHost, projectId!, id);
    }
    if (changed) _resetRoomTokens();
    _refreshRoomTokens(immediate: true);
    if (remote != null) {
      for (final entry in _members.entries) {
        final cached = _presence['$id/${entry.key}']?.$2;
        entry.value.value = cached ??
            entry.value.value.copyWith(status: MemberStatus.idle, queued: 0, activity: null, modelVerified: false);
      }
      scribe.value = _scribes[id]?.$2 ?? const ScribeInfo(status: ScribeStatus.idle, model: 'gpt-6-luna');
    }
    _roomLru.remove(id);
    _roomLru.add(id);
    final controller = _controllers.putIfAbsent(id, () {
      final c = RoomController(
        roomId: id,
        backend: backend,
        onSnapshot: _presenceSnapshot,
        capabilities: capabilities,
        draft: _drafts.putIfAbsent(id, ComposerDraft.new),
      );
      c.addListener(_syncAttention);
      return c;
    });
    final ready = controller.open();
    _evictOldRooms();
    final r = _rooms[id];
    if (r != null && r.unread > 0) {
      _rooms[id] = r.copyWith(unread: 0);
      roomsTick.value++;
    }
    unawaited(backend.markRead(id).then((_) {}, onError: (Object err) => DiagLog.record('room.markRead', err)));
    if (changed) notifyListeners();
    return ready;
  }

  /// F8：保留当前活跃房间 + 最近 2 个房间控制器，超出上限按 LRU 释放，控制内存占用。
  void _evictOldRooms() {
    while (_roomLru.length > maxCachedRooms) {
      final candidate = _roomLru.first;
      if (candidate == roomId) break;
      _roomLru.removeAt(0);
      final removed = _controllers.remove(candidate);
      if (removed != null) {
        AppWindows.instance.closeForRoom(connectionKey, candidate);
        removed.removeListener(_syncAttention);
        removed.dispose();
      }
    }
  }

  Future<Room> createRoom({required String name, required List<String> memberIds, String goal = ''}) async {
    final pid = projectId;
    if (pid == null) throw const BackendException('请先选择一个项目');
    final created = await backend.createRoom(pid, name: name, memberIds: memberIds, goal: goal);
    _rooms[created.id] = created;
    projects = [
      for (final p in projects)
        if (p.id == pid)
          p.copyWith(rooms: [...p.rooms.where((r) => r.id != created.id), created])
        else
          p,
    ];
    roomsTick.value++;
    selectRoom(created.id);
    notifyListeners();
    return created;
  }

  Future<void> setGitWriteLock(String? memberId) async {
    final pid = projectId;
    if (pid == null) return;
    final git = remote != null ? await remote!.lockWriter(pid, roomId!, memberId) : await backend.setGitWriteLock(pid, memberId);
    _applyProjectGit(pid, git);
  }

  void showContext(ContextTab tab) {
    contextTab.value = tab;
    contextOpen.value = true;
    contextReveal.value++;
  }

  void openArtifact(String artifactId) {
    roomController?.selectedArtifact.value = artifactId;
    showContext(ContextTab.artifacts);
  }

  Future<void> resolveApproval(ApprovalRequest a, String optionId, {List<String>? prefix}) =>
      backend.resolveApproval(a.id, optionId, prefix: prefix);

  Future<ApprovalRulesDoc> getApprovalRules(String rid, String memberId) =>
      backend.getApprovalRules(rid, memberId);

  Future<ApprovalRulesDoc> putApprovalRules(
    String rid,
    String memberId,
    List<ApprovalRule> rules, {
    required String etag,
  }) async {
    final doc = await backend.putApprovalRules(rid, memberId, rules, etag: etag);
    approvalRulesTick.value++;
    return doc;
  }

  Future<QuestionRequest> answerQuestion(QuestionRequest q, {Json? answers, bool cancel = false}) async {
    final updated = await backend.answerQuestion(q.id, answers: answers, cancel: cancel);
    _hostQuestions.remove(q.id);
    final c = _controllers[q.roomId];
    if (c != null) {
      c.apply(QuestionAnswered(updated));
    }
    _syncAttention();
    return updated;
  }

  /// 精准停止某位成员当前或指定卡片（turnKey）的任务。
  Future<void> cancelTurn(String memberId, {String? roomId, String? turnKey}) {
    final rid = roomId ?? this.roomId;
    final key = turnKey ?? member(memberId)?.value.turnKey;
    if (remote != null && rid != null) return remote!.roomCancel(rid, memberId, key);
    return backend.cancelTurn(memberId, roomId: rid, turnKey: key);
  }

  /// F9 / B29：刷新 0.8 全局注意力收件箱。
  Future<AttentionFeed?> refreshAttention({String? roomId}) async {
    if (_disposed || _backend == null || (!capabilities.attention && !isDemo)) return null;
    final source = backend;
    try {
      final feed = await source.getAttention(roomId: roomId);
      if (_disposed || !identical(_backend, source)) return null;
      if (roomId == null) serverAttention.value = feed;
      return feed;
    } on Object catch (e) {
      DiagLog.record('host.attention', e);
      return null;
    }
  }

  Future<void> ackAttention(String roomId, String attentionId) async {
    await backend.ackAttention(roomId, attentionId);
    unawaited(refreshAttention());
  }

  /// B12：刷新宿主健康与后台副作用状态。
  Future<HostHealth?> refreshHostHealth() async {
    if (_disposed || _backend == null || (!capabilities.hostHealth && !isDemo)) return null;
    final source = backend;
    try {
      final h = await source.hostHealth();
      if (_disposed || !identical(_backend, source)) return null;
      hostHealth.value = h;
      return h;
    } on Object catch (e) {
      DiagLog.record('host.health', e);
      return null;
    }
  }

  /// F13 / B24：向正在执行的成员热注入插话。
  Future<SteerReceipt> steerMember(
    String roomId,
    String memberId, {
    required String turnKey,
    required String text,
    String? clientMessageId,
  }) =>
      backend.steerMember(roomId, memberId, turnKey: turnKey, text: text, clientMessageId: clientMessageId);

  /// F16 / B22：审批成员提交的执行计划。
  Future<WorkPlan> resolvePlan(
    String planId, {
    required String decision,
    Object? comments,
    int? expectedVersion,
  }) async {
    final updated = await backend.resolvePlan(
      planId,
      decision: decision,
      comments: comments,
      expectedVersion: expectedVersion,
    );
    _controllers[updated.roomId]?.apply(PlanUpdated(updated));
    collabTick.value++;
    if (capabilities.attention) unawaited(refreshAttention());
    return updated;
  }

  /// F19 / B28：批准或拒绝书记员记忆修订提案。
  Future<void> resolveMemoryProposal(String rid, String proposalId, {required String decision}) async {
    await backend.resolveMemoryProposal(rid, proposalId, decision: decision);
    unawaited(_controllers[rid]?.refreshMemoryProposals());
    collabTick.value++;
    if (capabilities.attention) unawaited(refreshAttention());
  }

  /// F19 / B25：从指定消息分叉出新圆桌，刷新项目列表并切换过去。
  Future<ForkReceipt> forkRoom(String sourceRoomId, {required String fromMessageId, required String name}) async {
    final receipt = await backend.forkRoom(
      sourceRoomId,
      fromMessageId: fromMessageId,
      name: name,
    );
    final freshProjects = await backend.listProjects();
    if (!_disposed) {
      projects = freshProjects;
      for (final p in projects) {
        for (final r in p.rooms) {
          _rooms[r.id] = r;
        }
      }
      roomsTick.value++;
      if (_rooms.containsKey(receipt.roomId)) {
        selectRoom(receipt.roomId);
      }
      notifyListeners();
    }
    return receipt;
  }

  /// B14：预热圆桌成员进程。
  Future<List<WarmSeatResult>> warmRoom(String rid, {List<String>? memberIds}) =>
      backend.warmRoom(rid, memberIds: memberIds);

  String buildDiagnosticsReport() => DiagLog.buildReport(
        clientVersion: kClientVersion,
        isDemo: isDemo,
        serverUrl: settings.serverUrl,
        deviceName: settings.deviceName,
        hostName: host?.name,
        hostVersion: host?.version,
        latencyMs: latency.value,
        capabilities: capabilities.features,
        activeRoomId: roomId,
        loadedRooms: _controllers.length,
      );

  void _applyProjectGit(String pid, GitState git) {
    projects = [for (final p in projects) p.id == pid ? p.copyWith(git: git) : p];
    roomsTick.value++;
    for (final c in _controllers.values) {
      if (c.board?.projectId == pid) {
        c.updateSharedGit(git);
      }
    }
    notifyListeners();
  }

  void _onEvent(BackendEvent e) {
    // 离线查看时事件流自己连上了：主机回来了，马上刷新并退出离线。
    if (offline.value) unawaited(reconnectNow());
    if (e is HostReset || (e is ProcessUpdated && e.roomId == roomId && e.group == 'usage')) {
      _refreshRoomTokens(immediate: e is HostReset);
    }
    if (e is ApprovalRequested && remote != null) {
      _hostApprovals[e.approval.id] = e.approval;
      _syncAttention();
    }
    if (e is ApprovalResolved && remote != null) {
      _hostApprovals.remove(e.approvalId);
      _syncAttention();
    }
    if (e is QuestionRequested) {
      _hostQuestions[e.question.id] = e.question;
      _syncAttention();
    }
    if (e is QuestionAnswered) {
      _hostQuestions.remove(e.question.id);
      _syncAttention();
    }
    if (e is ApprovalRulesUpdated) {
      approvalRulesTick.value++;
    }
    if (e is AttentionChanged ||
        e is PlanUpdated ||
        e is MemoryProposalUpdated ||
        e is ApprovalRequested ||
        e is ApprovalResolved ||
        e is QuestionRequested ||
        e is QuestionAnswered ||
        e is RunUserItemUpdatedEvent ||
        e is RunWorktreeConflictEvent ||
        e is RunCreatedEvent) {
      if (capabilities.attention) unawaited(refreshAttention());
    }
    if (e is HostHealthUpdated) {
      hostHealth.value = e.health;
    }
    if (e case HostSettingsUpdated(settings: final settings?)) {
      _applyHostSettings(settings);
    } else if (e is HostSettingsUpdated || e is OrchestratorSettingsUpdatedEvent || e is HostReset) {
      unawaited(refreshHostOrchestratorLimit());
    }
    if (e is HostSettingsUpdated ||
        e is AcpProfileUpdated ||
        e is AutomationUpdated ||
        e is ProactiveUpdated ||
        e is UsageUpdated ||
        e is MemoryUpdated ||
        e is ReviewUpdated ||
        e is OrchestratorHabitsUpdatedEvent ||
        e is OrchestratorTemplateUpdatedEvent ||
        e is OrchestratorSettingsUpdatedEvent) {
      collabTick.value++;
    }
    switch (e) {
      case ProjectChanged(:final project):
        registerProject(project);
      case HostReset(:final data):
        projects = (data['projects'] as List).map((p) => Project.fromJson((p as Map).cast<String, Object?>())).toList();
        _presence.clear();
        _scribes.clear();
        _rooms.clear();
        _roomLayouts.clear();
        _roomSendModes.clear();
        hostMaxActiveRunsPerRoom.value = 1;
        _hostApprovals.clear();
        _hostQuestions.clear();
        for (final v in (data['approvals'] as List? ?? [])) {
          final a = ApprovalRequest.fromJson((v as Map).cast<String, Object?>());
          _hostApprovals[a.id] = a;
        }
        for (final v in (data['questions'] as List? ?? [])) {
          final q = QuestionRequest.fromJson((v as Map).cast<String, Object?>());
          if (q.isPending) _hostQuestions[q.id] = q;
        }
        _syncAttention();
        for (final p in projects) {
          for (final r in p.rooms) {
            _rooms[r.id] = r;
          }
        }
        _workspaces.clear();
        workspacesTick.value++;
        final cachedRooms = _controllers.keys.toList();
        if ((roomId != null && !_rooms.containsKey(roomId)) || project == null) {
          roomId = null;
          _resetRoomTokens();
          final fallback = _restoreWorkspace();
          if (fallback != null) unawaited(selectRoom(fallback.id));
        }
        // F8：HostReset 仅重载当前可见房间，其余缓存房间直接释放以免惊群请求。
        for (final rid in cachedRooms) {
          if (rid == roomId) {
            unawaited(_controllers[rid]!.load());
          } else {
            _roomLru.remove(rid);
            final removed = _controllers.remove(rid);
            if (removed != null) {
              AppWindows.instance.closeForRoom(connectionKey, rid);
              removed.removeListener(_syncAttention);
              removed.dispose();
            }
          }
        }
        roomsTick.value++;
        notifyListeners();
      case MemberProfileChanged(:final memberId, :final profile):
        // F7：事件直接携带公开档案摘要时免去二次 REST 拉取。
        if (profile != null) {
          _applyProfile(profile);
        } else {
          unawaited(fetchProfile(memberId).then((_) {}, onError: (Object err) => DiagLog.record('profile.event', err)));
        }
      case RosterChanged(:final roomId, :final memberId, :final added, :final memberIds):
        _applyRoster(roomId, memberIds);
        if (added && !_members.containsKey(memberId)) {
          unawaited(fetchProfile(memberId).then((_) {}, onError: (Object err) => DiagLog.record('roster.profile', err)));
        }
      case WorkspaceChanged(:final workspace):
        _putWorkspace(workspace);
      case AgentSettingsChanged(:final settings):
        _agentSettings['${settings.roomId}/${settings.memberId}'] = settings;
        workspacesTick.value++;
      case AutocompleteSettingsChanged(:final settings):
        autocomplete.applyRemoteSettings(settings);
      case MemberChanged(:final member):
        if (e.roomId != null) {
          _remember(e.roomId!, member, BackendEvent.sequences[e] ?? 0);
          _recomputeMood();
          return;
        }
        final n = _members[member.id];
        if (n == null) {
          _members[member.id] = ValueNotifier(member);
          notifyListeners();
        } else {
          n.value = member;
        }
        presenceTick.value++;
        _recomputeMood();
      case RoomActivityChanged(:final roomId, :final active):
        final room = _rooms[roomId];
        if (room != null && room.active != active) {
          _rooms[roomId] = room.copyWith(active: active);
          roomsTick.value++;
        }
      case RoomChanged(:final room):
        if (!_rooms.containsKey(room.id)) {
          projects = [
            for (final p in projects)
              p.id == room.projectId ? p.copyWith(rooms: [...p.rooms.where((r) => r.id != room.id), room]) : p,
          ];
        }
        _rooms[room.id] = room.id == roomId ? room.copyWith(unread: 0) : room;
        roomsTick.value++;
      case ProjectGitChanged(:final projectId, :final git):
        _applyProjectGit(projectId, git);
      case ScribeStatusChanged(:final scribe):
        if (e.roomId != null) _scribes[e.roomId!] = (BackendEvent.sequences[e] ?? 0, scribe);
        if (e.roomId == null || e.roomId == roomId) this.scribe.value = scribe;
      default:
        final rid = e.roomId;
        if (rid != null) _controllers[rid]?.apply(e);
    }
  }

  void _syncAttention() {
    final nextApprovals = (remote != null
            ? _hostApprovals.values.toList()
            : [for (final c in _controllers.values) ...c.pending])
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    final prevA = pendingApprovals.value;
    final sameA = prevA.length == nextApprovals.length &&
        [for (var i = 0; i < nextApprovals.length; i++) prevA[i].id == nextApprovals[i].id].every((x) => x);
    if (!sameA) pendingApprovals.value = nextApprovals;

    final qMap = <String, QuestionRequest>{
      for (final e in _hostQuestions.entries)
        if (e.value.isPending) e.key: e.value,
    };
    for (final c in _controllers.values) {
      for (final q in c.questions) {
        if (q.isPending) {
          qMap[q.id] = q;
        } else {
          qMap.remove(q.id);
        }
      }
    }
    final nextQuestions = qMap.values.toList()..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    final prevQ = pendingQuestions.value;
    final sameQ = prevQ.length == nextQuestions.length &&
        [for (var i = 0; i < nextQuestions.length; i++) prevQ[i].id == nextQuestions[i].id].every((x) => x);
    if (!sameQ) pendingQuestions.value = nextQuestions;
  }

  void _recomputeMood() {
    final active = _members.values.map((n) => n.value).where((m) => m.status.isActive).toList();
    final busy = active.where((m) => m.status.isBusy).length;
    final streaming = active.where((m) => m.status == MemberStatus.streaming || m.status == MemberStatus.thinking).length;
    if (activeStreamingCount.value != streaming) {
      activeStreamingCount.value = streaming;
    }
    final waiting = active.any((m) => m.status == MemberStatus.awaitingApproval);
    final energy = (0.14 + busy * 0.3 + (waiting ? 0.08 : 0)).clamp(0.0, 1.0);
    final colors = active.isEmpty ? brandGradient : [for (final m in active) memberStyle(m.id).solid];
    mood.value = AmbientMood(energy, colors);
  }

  void _startPing() {
    _pingTimer?.cancel();
    Future<void> tick() async {
      final b = _backend;
      if (b == null || phase != ConnectionPhase.connected) return;
      if (offline.value) return;
      try {
        final ms = await b.ping();
        if (_disposed || !identical(_backend, b)) return;
        _pingFailures = 0;
        latency.value = ms;
      } on Object catch (e) {
        if (_disposed || !identical(_backend, b)) return;
        DiagLog.record('host.ping', e);
        latency.value = null;
        // 连续两次心跳都连不上：改为离线查看（显示本机缓存），后台继续重试。
        if (e is BackendException && e.unreachable && b is RemoteBackend && ++_pingFailures >= 2) {
          _pingTimer?.cancel();
          _pingTimer = null;
          _enterOffline();
          notifyListeners();
        }
      }
    }

    unawaited(tick());
    // F8：REST ping 降频至 15 秒，降低后台唤醒。
    _pingTimer = Timer.periodic(const Duration(seconds: 15), (_) => tick());
  }

  @override
  void dispose() {
    _disposed = true;
    AppWindows.instance.closeForConnection(connectionKey);
    _pingTimer?.cancel();
    _reconnectTimer?.cancel();
    _flushPendingCleanup();
    for (final c in _controllers.values) {
      c.removeListener(_syncAttention);
      c.dispose();
    }
    _controllers.clear();
    _roomLru.clear();
    for (final n in _members.values) {
      n.dispose();
    }
    _members.clear();
    _roomTokenRefresh?.cancel();
    roomTokens.dispose();
    latency.dispose();
    offline.dispose();
    updates.dispose();
    mood.dispose();
    scribe.dispose();
    roomsTick.dispose();
    contextTab.dispose();
    contextOpen.dispose();
    sidebarOpen.dispose();
    contextReveal.dispose();
    composerInsert.dispose();
    presenceTick.dispose();
    profiles.dispose();
    workspacesTick.dispose();
    pendingApprovals.dispose();
    pendingQuestions.dispose();
    serverAttention.dispose();
    hostHealth.dispose();
    activeStreamingCount.dispose();
    approvalRulesTick.dispose();
    collabTick.dispose();
    layoutTick.dispose();
    hostMaxActiveRunsPerRoom.dispose();
    hostSettingsDoc.dispose();
    unawaited(_sub?.cancel());
    unawaited((_backend ?? _openingBackend)?.close());
    autocomplete.dispose();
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
