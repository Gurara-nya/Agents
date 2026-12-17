part of 'mock_backend.dart';

/// 演示用的成员档案、圆桌席位与项目目录，行为对齐 AgentsHost 0.5.0：
///
/// * 档案与工作区都带 ETag，过期的 If-Match 返回 412 revision_conflict；
/// * 已有原生会话的成员换目录必须显式 newSession，否则 409 session_rebind_required；
/// * 成员忙碌时，不能换目录或移出（member_busy）；
/// * 目录不存在返回 404 directory_not_found，可先在目录选择器里新建。
class _MockRoster {
  _MockRoster(this.b);
  final MockBackend b;

  final profiles = <String, MemberProfile>{};
  final _seats = <String, _Seat>{};
  final _past = <String, List<PastSession>>{};
  final _dirs = <String, Set<String>>{};
  final _refreshed = <Vendor>{};

  static const _catalog = {
    Vendor.openai: ['gpt-6.2-astra', 'gpt-6.2-sol', 'gpt-6.2-codex', 'gpt-6-luna'],
    Vendor.google: ['gemini-4-carbon', 'gemini-4-neon', 'gemini-4-pro', 'gemini-4-flash'],
    Vendor.manual: ['manual'],
    Vendor.deepseek: ['deepseek-v4-flash'],
  };

  static const _modelNames = {
    'gemini-4-carbon': 'Gemini 4 Carbon',
    'gemini-4-neon': 'Gemini 4 Neon',
    'gemini-4-pro': 'Gemini 4 Pro',
    'gemini-4-flash': 'Gemini 4 Flash',
    'gpt-6.2-astra': 'GPT-6.2 Astra',
    'gpt-6.2-sol': 'GPT-6.2 Sol',
    'gpt-6.2-codex': 'GPT-6.2 Codex',
    'gpt-6-luna': 'GPT-6 Luna',
  };

  void seed(DateTime base) {
    const roles = {
      'astra': ('方案设计与收敛：先拟方案，再按复核意见改写', '先给出可执行的方案并列出假设；被指出风险时直接改写，说明取舍。'),
      'sol': ('测试与落地：补测试、跑命令、整理结果', '每次提交都附上可复现的命令与实际输出，没跑过的不写“通过”。'),
      'carbon': ('异常路径复核：断网、并发、重复投递', '优先找边界条件；结论要有模拟或测试结果支撑。'),
    };
    const aliasesById = {
      'sol': ['小索'],
      'astra': ['架构师'],
    };
    for (final m in b._members.values.toList()) {
      final role = roles[m.id];
      profiles[m.id] = MemberProfile(
        id: m.id,
        name: m.name,
        vendor: m.vendor,
        model: m.model,
        description: role?.$1 ?? '',
        aliases: aliasesById[m.id] ?? const [],
        instructions: role?.$2 ?? '',
        builtin: true,
        etag: '"profile-1"',
      );
      b._members[m.id] = m.withProfile(profiles[m.id]!);
    }
    profiles['backend-review'] = const MemberProfile(
      id: 'backend-review',
      name: '后端审阅员',
      vendor: Vendor.openai,
      model: 'gpt-6.2-sol',
      description: '检查后端接口和数据一致性',
      instructions: '引用具体接口与测试结果，列出仍待核对的事项。',
      color: '#3977A9',
      etag: '"profile-1"',
    );
    profiles['ux-critic'] = const MemberProfile(
      id: 'ux-critic',
      name: '体验评审',
      vendor: Vendor.google,
      model: 'gemini-4-pro',
      description: '从用户视角检查交互与文案',
      instructions: '每条意见都给出具体界面位置和改法。',
      color: '#E5486F',
      archived: true,
      revision: 3,
      etag: '"profile-3"',
    );

    _dirs['p-sync'] = {'src', 'src/sync', 'src/sync/transport', 'src/cli', 'tests', 'tests/fixtures', 'docs', 'scripts'};
    _dirs['p-bench'] = {
      'server',
      'server/room_server',
      'server/tests',
      'client',
      'client/lib',
      'client/test',
      'agy_acp',
      'docs',
    };

    for (final r in b._rooms.values) {
      for (final mid in r.memberIds) {
        final session = r.sessions[mid];
        _seats['${r.id}/$mid'] = _Seat(
          session: session,
          evidence: session == null ? 'configured' : 'nativeMetadata',
          checkedAt: session == null ? null : base,
          nativeMatches: session != null,
        );
      }
    }
    // 几种典型情况：指定子目录、只有启动参数证据、原生目录与配置不一致（附一条旧会话）。
    _seats['r-retry/sol']!
      ..sub = 'tests'
      ..evidence = 'launchArguments'
      ..nativeMatches = false
      ..checkedAt = null;
    _seats['r-bridge/astra']!.sub = 'server';
    _seats['r-bridge/sol']!.sub = 'client';
    _seats['r-bridge/carbon']!
      ..sub = 'server'
      ..nativeCwd = r'D:\work\agents-workbench'
      ..nativeMatches = false;
    _past['r-bridge/carbon'] = [
      PastSession(
        sessionId: '3c0e9a51-7d2b-4b8e-a0f4-5e61d2c8b9a7',
        model: 'gemini-4-carbon',
        workspace: MemberWorkspace(
          roomId: 'r-bridge',
          memberId: 'carbon',
          projectId: 'p-bench',
          projectName: 'agents-workbench',
          configuredCwd: r'D:\work\agents-workbench',
          displayCwd: r'D:\work\agents-workbench',
        ),
        endedAt: base.subtract(const Duration(days: 1)),
      ),
    ];
  }

  // -------------------------------------------------------------------------
  // 路径与工作区
  // -------------------------------------------------------------------------

  Project _project(String id) =>
      b._projects.where((p) => p.id == id).firstOrNull ??
      (throw const BackendException('请先登记或创建工作项目', status: 404, code: 'project_not_found'));

  static String _join(String root, String sub) => sub.isEmpty ? root : '$root\\${sub.replaceAll('/', '\\')}';

  _Seat _seat(String roomId, String mid) => _seats.putIfAbsent('$roomId/$mid', _Seat.new);

  Room _room(String roomId) =>
      b._rooms[roomId] ?? (throw const BackendException('未知圆桌', status: 404, code: 'room_not_found'));

  /// 成员在本桌的工作目录（演示里回合过程、审批和工具都用它）。
  String cwdOf(String roomId, String mid) {
    final room = b._rooms[roomId];
    if (room == null) return b._projectPath[roomId] ?? '';
    final seat = _seats['$roomId/$mid'];
    final pid = seat?.projectId ?? room.projectId;
    final root = b._projects.where((p) => p.id == pid).firstOrNull?.path ?? b._projectPath[roomId] ?? '';
    return _join(root, seat?.sub ?? '');
  }

  MemberWorkspace workspace(String roomId, String mid) {
    final room = _room(roomId);
    final scribe = mid == scribeId;
    final seat = scribe ? _Seat() : _seat(roomId, mid);
    final pid = seat.projectId ?? room.projectId;
    final project = _project(pid);
    final configured = _join(project.path, seat.sub);
    final active = b._members[mid]?.status.isActive ?? false;
    final native = seat.nativeCwd ?? (seat.nativeMatches ? configured : null);
    final available = seat.sub.isEmpty || (_dirs[pid]?.contains(seat.sub) ?? false);
    return MemberWorkspace(
      roomId: roomId,
      memberId: mid,
      roomName: room.name,
      memberName: scribe ? '轻量书记员' : (profiles[mid]?.name ?? mid),
      roomProjectId: room.projectId,
      projectId: pid,
      projectName: project.name,
      projectRoot: project.path,
      relativePath: seat.sub,
      configuredCwd: configured,
      displayCwd: native ?? configured,
      displaySource: native != null
          ? (active ? WorkspaceSource.native : WorkspaceSource.lastNative)
          : (active ? WorkspaceSource.process : WorkspaceSource.configuration),
      processCwd: active ? configured : null,
      lastLaunchCwd: seat.session == null && seat.evidence == 'configured' ? null : configured,
      nativeCwd: native,
      matchesConfigured: native == null ? null : native == configured,
      available: available,
      nativeSessionId: scribe ? null : seat.session,
      checkedAt: seat.checkedAt,
      evidence: scribe ? 'configured' : seat.evidence,
      sourceMode: scribe
          ? 'projectReadOnly'
          : (seat.projectId != null || seat.sub.isNotEmpty ? 'assigned' : 'roomProject'),
      writable: !scribe,
      revision: seat.version,
      etag: '"workspace-${seat.version}"',
    );
  }

  /// 校验目标目录：绝对路径匹配到最具体的已登记项目；子目录必须存在。
  (String, String) _target(String roomId, WorkspaceTarget t) {
    final room = _room(roomId);
    var pid = t.projectId ?? room.projectId;
    var sub = (t.relativePath ?? '').replaceAll('\\', '/');
    if (t.cwd != null) {
      final raw = t.cwd!.replaceAll('/', '\\');
      final roots = [...b._projects]..sort((x, y) => y.path.length.compareTo(x.path.length));
      final p = roots.where((p) => raw == p.path || raw.startsWith('${p.path}\\')).firstOrNull;
      if (p == null) {
        throw const BackendException('请先登记该工作目录所属的 Git 项目', status: 409, code: 'workspace_not_registered');
      }
      pid = p.id;
      sub = raw == p.path ? '' : raw.substring(p.path.length + 1).replaceAll('\\', '/');
    }
    _project(pid);
    sub = sub.split('/').where((s) => s.isNotEmpty && s != '.').join('/');
    if (sub.split('/').contains('..')) {
      throw const BackendException('relativePath 应为项目相对目录', status: 400, code: 'invalid_workspace');
    }
    if (sub.isNotEmpty && !(_dirs[pid]?.contains(sub) ?? false)) {
      throw const BackendException('成员工作目录不存在', status: 404, code: 'directory_not_found');
    }
    return (pid, sub);
  }

  void _checkTag(String sent, String current) {
    if (sent != current) {
      throw BackendException('配置已变化，请重新读取', status: 412, code: 'revision_conflict', details: {'etag': current});
    }
  }

  void _idle(String roomId, String mid) {
    if (b._members[mid]?.status.isActive ?? false) {
      throw const BackendException('此成员还有活动或已排队的任务', status: 409, code: 'member_busy');
    }
  }

  // -------------------------------------------------------------------------
  // 档案
  // -------------------------------------------------------------------------

  List<MemberProfile> list(bool includeArchived) => [
        for (final p in profiles.values)
          if (includeArchived || !p.archived) p.copyWith(instructions: null),
      ];

  MemberProfile get(String id) =>
      profiles[id] ?? (throw const BackendException('没有这个成员', status: 404, code: 'member_not_found'));

  static final _idPattern = RegExp(r'^[a-z][a-z0-9_-]{0,47}$');

  void _validate(Json f) {
    for (final k in const ['name', 'model']) {
      if (f.containsKey(k) && (f[k] as String? ?? '').trim().isEmpty) {
        throw BackendException('成员字段格式无效', status: 400, code: 'invalid_profile', details: {'field': k});
      }
    }
    final color = f['color'];
    if (color != null && !RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(color as String)) {
      throw const BackendException('颜色须为六位十六进制颜色值', status: 400, code: 'invalid_profile');
    }
  }

  void _checkAliases(String? selfId, String name, List<String> aliases) {
    final normSelf = <String, String>{};
    for (final raw in [name, ...aliases]) {
      final k = raw.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
      if (k.isEmpty) continue;
      normSelf[k] = raw.trim();
    }
    for (final other in profiles.values) {
      if (other.id == selfId || other.archived) continue;
      final taken = <String>{
        other.name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' '),
        for (final a in other.aliases) a.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' '),
      };
      for (final entry in normSelf.entries) {
        if (taken.contains(entry.key)) {
          throw BackendException(
            '别名「${entry.value}」与 ${other.name} 的名字冲突',
            status: 409,
            code: 'alias_conflict',
            details: {'alias': entry.value, 'memberId': other.id, 'memberName': other.name},
          );
        }
      }
    }
  }

  MemberProfile create(ProfileDraft d) {
    final body = d.toCreateJson();
    _validate(body);
    _checkAliases(null, d.name, d.aliases);
    final id = (d.id == null || d.id!.isEmpty) ? newId('member').toLowerCase().replaceAll(RegExp('[^a-z0-9_-]'), '') : d.id!;
    if (!_idPattern.hasMatch(id) || const {'user', 'system', 'all', 'host', 'scribe', 'orchestrator'}.contains(id)) {
      throw const BackendException('成员 ID 应为小写字母开头的稳定标识', status: 400, code: 'invalid_member_id');
    }
    if (profiles.containsKey(id)) throw const BackendException('该成员 ID 已存在', status: 409, code: 'member_exists');
    final p = MemberProfile(
      id: id,
      name: d.name.trim(),
      vendor: d.vendor,
      model: d.model.trim(),
      description: d.description.trim(),
      aliases: [for (final a in d.aliases) if (a.trim().isNotEmpty) a.trim()],
      instructions: d.instructions.trim(),
      color: d.color,
      etag: '"profile-1"',
    );
    profiles[id] = p;
    b._members[id] = Member(
      id: id,
      name: p.name,
      vendor: p.vendor,
      model: p.model,
      description: p.description,
      color: p.color,
      defaultModel: p.model,
      profileEtag: p.etag,
    );
    b._emit(MemberProfileChanged(memberId: id, revision: 1, archived: false, profile: p.copyWith(instructions: null)));
    return p;
  }

  MemberProfile update(String id, Json patch, String etag) {
    final p = get(id);
    _checkTag(etag, p.etag);
    _validate(patch);
    if (id == scribeId || (p.builtin && patch['archived'] == true)) {
      throw const BackendException('此系统成员操作不可用', status: 409, code: 'system_member');
    }
    if (patch['archived'] == true) {
      final rooms = [for (final r in b._rooms.values) if (r.memberIds.contains(id)) r.id];
      if (rooms.isNotEmpty) {
        throw BackendException('先将成员从使用中的圆桌移除', status: 409, code: 'member_in_use', details: {'roomIds': rooms});
      }
    }
    final nextAliases = patch.containsKey('aliases') && patch['aliases'] is List
        ? [for (final a in patch['aliases'] as List) if ('$a'.trim().isNotEmpty) '$a'.trim()]
        : p.aliases;
    final nextName = (patch['name'] as String?)?.trim() ?? p.name;
    if (patch['archived'] != true) {
      _checkAliases(id, nextName, nextAliases);
    }
    final next = p.copyWith(
      name: nextName,
      model: (patch['model'] as String?)?.trim(),
      description: (patch['description'] as String?)?.trim(),
      aliases: nextAliases,
      instructions: patch.containsKey('instructions') ? (patch['instructions'] as String).trim() : p.instructions,
      color: patch.containsKey('color') ? patch['color'] : p.color,
      archived: patch['archived'] as bool?,
    );
    final changed = next.name != p.name ||
        next.model != p.model ||
        next.description != p.description ||
        next.aliases.join('\u0000') != p.aliases.join('\u0000') ||
        next.instructions != p.instructions ||
        next.color != p.color ||
        next.archived != p.archived;
    if (!changed) return p;
    final saved = next.copyWith(revision: p.revision + 1, etag: '"profile-${p.revision + 1}"');
    profiles[id] = saved;
    final m = b._members[id];
    if (m != null) b._members[id] = m.withProfile(saved);
    // 角色默认模型更新后，推进所有跟随默认的席位 revision。
    if (next.model != p.model) {
      for (final roomId in b._rooms.keys) {
        final key = '$roomId/$id';
        final cur = _settings[key];
        if (cur == null || !cur.$2.containsKey('_seatModel')) {
          final rev = (cur?.$1 ?? 1) + 1;
          _settings[key] = (rev, cur?.$2 ?? Map<String, Object?>.from(MockBackend._settingsFor(id)));
        }
      }
    }
    b._emit(MemberProfileChanged(memberId: id, revision: saved.revision, archived: saved.archived, profile: saved.copyWith(instructions: null)));
    return saved;
  }

  ModelCatalog catalog(Vendor v, bool refresh) {
    if (refresh || v == Vendor.deepseek) _refreshed.add(v);
    final configured = {for (final p in profiles.values) if (p.vendor == v) p.model};
    final list = _refreshed.contains(v) ? {...configured, ...?_catalog[v]}.toList() : configured.toList();
    return ModelCatalog(
      vendor: v,
      models: list,
      modelDetails: [
        for (final id in list) ModelDetail(id: id, name: _modelNames[id] ?? id),
      ],
      source: _refreshed.contains(v) ? 'nativeCatalog' : 'configuredProfiles',
      checkedAt: _refreshed.contains(v) ? DateTime.now() : null,
    );
  }

  // -------------------------------------------------------------------------
  // 名单与目录
  // -------------------------------------------------------------------------

  Member invite(String roomId, {String? memberId, ProfileDraft? profile, WorkspaceTarget? workspace}) {
    final room = _room(roomId);
    if ((memberId == null) == (profile == null)) {
      throw const BackendException('选择已有成员或提供新角色配置', status: 400, code: 'invalid_profile');
    }
    final target = workspace == null ? null : _target(roomId, workspace);
    final MemberProfile p;
    if (profile != null) {
      p = create(profile);
    } else {
      p = get(memberId!);
      if (p.archived || memberId == scribeId) {
        throw const BackendException('请选择可参会成员', status: 409, code: 'member_unavailable');
      }
    }
    final mid = p.id;
    final seat = _seat(roomId, mid);
    final changed = target != null && (target.$1 != (seat.projectId ?? room.projectId) || target.$2 != seat.sub);
    if (room.memberIds.contains(mid)) {
      if (changed) throw const BackendException('成员已在本桌，请使用工作目录配置接口', status: 409, code: 'member_exists');
      return _roomMember(roomId, mid);
    }
    if (changed && seat.session != null) {
      throw const BackendException('该角色已有原生会话，请先按原目录加入再显式切换', status: 409, code: 'session_rebind_required');
    }
    if (target != null) {
      seat
        ..projectId = target.$1 == room.projectId ? null : target.$1
        ..sub = target.$2
        ..nativeCwd = null
        ..nativeMatches = false
        ..checkedAt = null
        ..evidence = 'configured';
    }
    seat.version++;
    b._members.putIfAbsent(
      mid,
      () => Member(id: mid, name: p.name, vendor: p.vendor, model: p.model, description: p.description, color: p.color),
    );
    final ids = [...room.memberIds, mid];
    final next = room.copyWith(
      memberIds: ids,
      sessions: {...room.sessions, if (seat.session != null) mid: seat.session!},
    );
    b._rooms[roomId] = next;
    b._emit(RosterChanged(roomId: roomId, memberId: mid, added: true, memberIds: ids));
    b._emit(RoomChanged(next));
    final member = _roomMember(roomId, mid);
    b._emit(MemberChanged(member, roomId));
    return member;
  }

  Member _roomMember(String roomId, String mid) =>
      (b._members[mid] ?? Member(id: mid, name: get(mid).name, vendor: get(mid).vendor, model: get(mid).model))
          .copyWith(workspace: workspace(roomId, mid));

  void remove(String roomId, String mid, String etag) {
    final room = _room(roomId);
    if (!room.memberIds.contains(mid)) throw const BackendException('成员不在本桌', status: 404, code: 'member_not_found');
    _checkTag(etag, workspace(roomId, mid).etag);
    _idle(roomId, mid);
    _seat(roomId, mid).version++;
    final ids = [for (final id in room.memberIds) if (id != mid) id];
    final next = room.copyWith(memberIds: ids);
    b._rooms[roomId] = next;
    b._emit(RosterChanged(roomId: roomId, memberId: mid, added: false, memberIds: ids));
    b._emit(RoomChanged(next));
  }

  List<MemberWorkspace> roomWorkspaces(String roomId) =>
      [for (final mid in _room(roomId).memberIds) workspace(roomId, mid), workspace(roomId, scribeId)];

  MemberWorkspace setWorkspace(String roomId, String mid, WorkspaceTarget t, String etag, bool newSession) {
    final room = _room(roomId);
    if (mid == scribeId) throw const BackendException('书记员使用宿主私有目录', status: 409, code: 'system_member');
    if (!room.memberIds.contains(mid)) throw const BackendException('成员不在本桌', status: 404, code: 'member_not_found');
    final old = workspace(roomId, mid);
    _checkTag(etag, old.etag);
    final target = _target(roomId, t);
    if (target.$1 == old.projectId && target.$2 == old.relativePath) return old;
    _idle(roomId, mid);
    final seat = _seat(roomId, mid);
    if (seat.session != null && !newSession) {
      throw BackendException(
        '切换已绑定会话的工作目录须显式传 newSession=true',
        status: 409,
        code: 'session_rebind_required',
        details: {'sessionId': seat.session},
      );
    }
    if (seat.session != null) {
      (_past['$roomId/$mid'] ??= []).insert(
        0,
        PastSession(
          sessionId: seat.session!,
          model: b._members[mid]?.model ?? '',
          workspace: old,
          endedAt: DateTime.now(),
        ),
      );
      final sessions = {...room.sessions}..remove(mid);
      final next = room.copyWith(sessions: sessions);
      b._rooms[roomId] = next;
      b._emit(RoomChanged(next));
    }
    seat
      ..projectId = target.$1 == room.projectId ? null : target.$1
      ..sub = target.$2
      ..session = null
      ..nativeCwd = null
      ..nativeMatches = false
      ..evidence = 'configured'
      ..checkedAt = null
      ..version += 1;
    final ws = workspace(roomId, mid);
    b._emit(WorkspaceChanged(ws));
    return ws;
  }

  MemberWorkspace verify(String roomId, String mid) {
    final seat = _seats['$roomId/$mid'];
    if (seat == null || seat.session == null) return workspace(roomId, mid);
    seat
      ..checkedAt = DateTime.now()
      ..evidence = 'nativeMetadata';
    if (seat.nativeCwd == null) seat.nativeMatches = true;
    final ws = workspace(roomId, mid);
    b._emit(WorkspaceChanged(ws));
    return ws;
  }

  List<MemberWorkspace> verifyAll(String roomId) {
    final room = _room(roomId);
    return [for (final mid in room.memberIds) verify(roomId, mid)];
  }

  List<PastSession> past(String roomId, String mid) => List.of(_past['$roomId/$mid'] ?? const []);

  MemberWorkspace restorePastSession(String roomId, String mid, String sessionId, String etag) {
    final room = _room(roomId);
    if (!room.memberIds.contains(mid)) throw const BackendException('成员不在本桌', status: 404, code: 'member_not_found');
    final old = workspace(roomId, mid);
    _checkTag(etag, old.etag);
    _idle(roomId, mid);
    final history = _past['$roomId/$mid'] ?? const <PastSession>[];
    final idx = history.indexWhere((s) => s.sessionId == sessionId);
    if (idx < 0) {
      throw const BackendException('历史会话不存在', status: 404, code: 'past_session_not_found');
    }
    final picked = history[idx];
    final seat = _seat(roomId, mid);
    final prevSession = seat.session;
    final nextHistory = List.of(history)..removeAt(idx);
    if (prevSession != null && prevSession != sessionId) {
      nextHistory.insert(
        0,
        PastSession(
          sessionId: prevSession,
          model: b._members[mid]?.model ?? '',
          workspace: old,
          endedAt: DateTime.now(),
        ),
      );
    }
    _past['$roomId/$mid'] = nextHistory;
    seat
      ..projectId = picked.workspace?.projectId == room.projectId ? null : picked.workspace?.projectId
      ..sub = picked.workspace?.relativePath ?? ''
      ..session = picked.sessionId
      ..nativeCwd = picked.workspace?.configuredCwd
      ..nativeMatches = true
      ..evidence = 'nativeMetadata'
      ..checkedAt = DateTime.now()
      ..version += 1;
    final updatedRoom = room.copyWith(sessions: {...room.sessions, mid: picked.sessionId});
    b._rooms[roomId] = updatedRoom;
    b._emit(RoomChanged(updatedRoom));
    final ws = workspace(roomId, mid);
    b._emit(WorkspaceChanged(ws));
    return ws;
  }

  // -------------------------------------------------------------------------
  // 运行设置
  // -------------------------------------------------------------------------

  final _settings = <String, (int, Json)>{};

  AgentOptions options(Vendor v, String model) {
    final known = {..._catalog[v] ?? const <String>[], for (final p in profiles.values) if (p.vendor == v) p.model};
    if (!known.contains(model)) {
      throw const BackendException('模型不在运行时目录中', status: 400, code: 'unsupported_model');
    }
    if (v == Vendor.deepseek) {
      return AgentOptions(vendor: v, model: model, modelName: model, reasoningEfforts: const ['off', 'low', 'high', 'max'],
          defaultReasoningEffort: 'high');
    }
    final base = v == Vendor.openai
        ? AgentOptions(
            vendor: v,
            model: model,
            modelName: _modelNames[model],
            reasoningEfforts: model.contains('luna') ? const ['low', 'medium'] : const ['low', 'medium', 'high', 'xhigh'],
            defaultReasoningEffort: 'medium',
            approvalPolicies: const ['untrusted', 'on-request', 'never'],
            approvalsReviewers: const ['user', 'auto_review'],
          )
        : AgentOptions(
            vendor: v,
            model: model,
            modelName: _modelNames[model],
            reasoningEfforts: model.contains('neon')
                ? const ['low', 'medium', 'high', 'xhigh']
                : const ['low', 'medium', 'high'],
            defaultReasoningEffort: 'medium',
            agyModes: const ['default', 'accept-edits', 'auto', 'plan'],
            defaultAgyMode: 'default',
            agyModeDetails: const [
              AgyModeDetail(value: 'default', name: 'Default', description: '写入文件与执行命令前逐项询问'),
              AgyModeDetail(value: 'accept-edits', name: 'Accept Edits', description: '自动批准文件编辑，执行命令前仍询问'),
              AgyModeDetail(value: 'auto', name: 'Auto', description: '自动放行安全操作，高危动作询问'),
              AgyModeDetail(value: 'plan', name: 'Plan', description: '仅规划与分析，不直接修改文件'),
            ],
            supportsAgentName: true,
            supportsTurbo: true,
          );
    return AgentOptions(
      vendor: base.vendor,
      model: base.model,
      modelName: base.modelName,
      reasoningEfforts: base.reasoningEfforts,
      defaultReasoningEffort: base.defaultReasoningEffort,
      agyModes: base.agyModes,
      defaultAgyMode: base.defaultAgyMode,
      agyModeDetails: base.agyModeDetails,
      accessModes: base.accessModes,
      approvalPolicies: base.approvalPolicies,
      approvalsReviewers: base.approvalsReviewers,
      supportsAgentName: base.supportsAgentName,
      supportsTurbo: base.supportsTurbo,
      permissionPresets: PermissionPresetOption.fallbackFor(base),
    );
  }

  AgentSettings settings(String roomId, String mid) {
    _room(roomId);
    final m = b._members[mid];
    final profile = profiles[mid];
    final vendor = profile?.vendor ?? m?.vendor ?? Vendor.openai;
    final (rev, rawOverrides) = _settings['$roomId/$mid'] ?? (1, Map<String, Object?>.from(MockBackend._settingsFor(mid)));
    final seatModel = rawOverrides['_seatModel'] as String?;
    final profileModel = profile?.model ?? m?.model ?? '';
    final effectiveModel = (seatModel != null && seatModel.isNotEmpty) ? seatModel : profileModel;
    final modelSource = (seatModel != null && seatModel.isNotEmpty) ? 'seat' : 'profile';
    final writable = mid != scribeId && vendor != Vendor.manual;
    final ultra = writable && b._collab.hostSettings.ultraMode;
    final cleanOverrides = {
      for (final e in rawOverrides.entries)
        if (!e.key.startsWith('_')) e.key: e.value,
    };
    final requested = <String, Object?>{
      'model': effectiveModel,
      'reasoningEffort': null,
      'accessMode': 'inherit',
      'approvalPolicy': null,
      'approvalsReviewer': null,
      'agyMode': null,
      'agyTurbo': false,
      'agentName': null,
      ...cleanOverrides,
    };
    var access = requested['accessMode'] as String? ?? 'inherit';
    access = writable ? (access == 'inherit' ? 'workspace-write' : access) : 'read-only';
    if (ultra) access = 'danger-full-access';
    final canWrite = access != 'read-only';
    final effectiveTurbo = vendor == Vendor.google && canWrite && (ultra || requested['agyTurbo'] == true);
    final effectiveAgyMode = ultra ? 'default' : canWrite ? (requested['agyMode'] ?? 'default') : 'plan';
    final effectiveMap = <String, Object?>{
      'model': effectiveModel,
      'reasoningEffort': ultra ? (vendor == Vendor.openai ? 'max' : 'highest') : requested['reasoningEffort'],
      'accessMode': access,
      'planGate': ultra ? 'off' : requested['planGate'] ?? 'off',
      'isolation': requested['isolation'] ?? 'shared',
      if (vendor == Vendor.openai) 'approvalPolicy': canWrite && !ultra ? (requested['approvalPolicy'] ?? 'untrusted') : 'never',
      if (vendor == Vendor.openai) 'approvalsReviewer': requested['approvalsReviewer'] ?? 'user',
      if (vendor == Vendor.deepseek) 'dshApprovalPolicy': access == 'workspace-write' ? requested['dshApprovalPolicy'] ?? 'ask' : 'never',
      if (vendor == Vendor.google) ...{
        'agyMode': effectiveAgyMode,
        'agyTurbo': effectiveTurbo,
        'agentName': requested['agentName'],
      },
    };
    final preset = ultra ? 'fullAccess' : (requested['permissionPreset'] as String?) ??
        AgentSettings(
          roomId: roomId,
          memberId: mid,
          vendor: vendor,
          requested: requested,
          effective: effectiveMap,
        ).inferPermissionPreset();

    final ws = workspace(roomId, mid);
    final scopeText = switch (access) {
      'read-only' => '只读：${ws.relativePath.isEmpty ? ws.projectName : ws.relativePath}',
      'danger-full-access' => '完全访问：可访问工作区及系统环境',
      _ => '可改：${ws.relativePath.isEmpty ? ws.projectName : ws.relativePath}',
    };
    final policyText = switch (preset) {
      'readOnly' => '只读模式，不能修改文件或执行写命令',
      'askFirst' => '触发宿主审批的命令和改动都会先询问你',
      'handsOff' => '目录内自动执行，不逐项弹出审批询问',
      'fullAccess' => '不限目录，执行命令和改文件都不再逐项询问（高风险）',
      _ => '命令和改动触发审批时按宿主规则处理，未命中时询问你',
    };
    final restrictions = <PermissionRestriction>[
      const PermissionRestriction(source: 'hostGuard', text: '进入宿主审批的操作须通过路径与 Git 安全守卫'),
      if (mid == scribeId) const PermissionRestriction(source: 'scribe', text: '书记员固定只读，仅维护双轨纪要'),
      if ((effectiveMap['planGate'] as String? ?? 'off') != 'off')
        const PermissionRestriction(source: 'planGate', text: '已开启计划先审，动工前需先经你批准'),
    ];
    for (final run in b._orch.runsByRoom[roomId] ?? const <OrchestratorRun>[]) {
      if (!run.state.isLive) continue;
      final activeReadOnly = run.observeOnly ||
          (run.plan?.tasks.any((t) =>
                  t.owner == mid &&
                  t.access == 'read-only' &&
                  run.tasks.any((tr) => tr.taskId == t.id && (tr.state == OrchTaskState.working || tr.state == OrchTaskState.planned))) ??
              false);
      if (activeReadOnly) {
        restrictions.add(PermissionRestriction(
          source: 'orchestratorTask',
          text: '当前任务由指挥运行「${run.title}」限制为只读',
        ));
        break;
      }
    }

    return AgentSettings(
      roomId: roomId,
      memberId: mid,
      vendor: vendor,
      revision: rev,
      etag: '"settings-$rev"',
      requested: requested,
      effective: effectiveMap,
      applied: vendor == Vendor.google
          ? {
              'model': effectiveModel,
              'reasoningEffort': effectiveMap['reasoningEffort'] ?? 'medium',
              'agyMode': effectiveAgyMode,
              'agyTurbo': effectiveTurbo,
              'skipPermissionsFlag': effectiveTurbo,
            }
          : {
              'model': effectiveModel,
              'reasoningEffort': effectiveMap['reasoningEffort'] ?? 'medium',
              'accessMode': access,
              if (vendor == Vendor.openai) 'approvalPolicy': effectiveMap['approvalPolicy'],
              if (vendor == Vendor.deepseek) 'dshApprovalPolicy': effectiveMap['dshApprovalPolicy'],
            },
      modelInfo: SeatModelInfo(
        value: effectiveModel,
        source: modelSource,
        profileDefault: profileModel,
        verified: m?.modelVerified ?? false,
      ),
      permission: PermissionInfo(
        preset: preset,
        summary: [scopeText, policyText],
        effective: effectiveMap,
        restrictions: restrictions,
      ),
      writeLockHeld: false,
      restrictedByWriteLock: false,
    );
  }

  AgentSettings updateSettings(String roomId, String mid, Json patch, String etag) {
    final cur = settings(roomId, mid);
    _checkTag(etag, cur.etag);
    if (b._members[mid]?.status.isActive ?? false) {
      throw const BackendException('成员正在工作或应用设置', status: 409, code: 'member_busy');
    }
    final allowed = {
      'model',
      'reasoningEffort',
      'permissionPreset',
      'accessMode',
      'planGate',
      'isolation',
      ...switch (cur.vendor) {
        Vendor.openai => const {'approvalPolicy', 'approvalsReviewer'},
        Vendor.google => const {'agyMode', 'agyTurbo', 'agentName'},
        Vendor.deepseek => const {'dshApprovalPolicy'},
        Vendor.manual => const <String>{},
      },
    };
    if (patch.isEmpty || patch.keys.any((k) => !allowed.contains(k))) {
      throw const BackendException('设置字段不适用于此运行时', status: 400, code: 'unsupported_setting');
    }
    if (patch.containsKey('permissionPreset') &&
        patch.keys.any((k) => const {'accessMode', 'approvalPolicy', 'agyMode', 'agyTurbo', 'dshApprovalPolicy'}.contains(k))) {
      throw const BackendException('permissionPreset 不可与旧原生权限字段混用', status: 400, code: 'unsupported_setting');
    }

    final (_, prevRaw) = _settings['$roomId/$mid'] ?? (1, Map<String, Object?>.from(MockBackend._settingsFor(mid)));
    final nextRaw = Map<String, Object?>.from(prevRaw);

    String nextModel = cur.model;
    if (patch.containsKey('model')) {
      final mv = patch['model'];
      if (mv == null) {
        nextRaw.remove('_seatModel');
        nextModel = profiles[mid]?.model ?? cur.profileDefaultModel;
      } else if (mv is String && mv.trim().isNotEmpty) {
        nextRaw['_seatModel'] = mv.trim();
        nextModel = mv.trim();
      } else {
        throw const BackendException('模型值无效', status: 400, code: 'unsupported_setting');
      }
    }

    if (patch.containsKey('permissionPreset')) {
      final preset = patch['permissionPreset'] as String? ?? '';
      if (!const {'readOnly', 'askFirst', 'autoRules', 'handsOff', 'fullAccess'}.contains(preset)) {
        throw const BackendException('未知的权限档位', status: 400, code: 'unsupported_setting');
      }
      if (mid == scribeId && preset != 'readOnly') {
        throw const BackendException('书记员使用只读工作目录', status: 400, code: 'scribe_read_only');
      }
      nextRaw['permissionPreset'] = preset;
      nextRaw.addAll(AgentSettings.legacyPatchForPreset(preset, cur.vendor));
    }

    for (final entry in patch.entries) {
      if (entry.key == 'model' || entry.key == 'permissionPreset') continue;
      if (entry.value == null) {
        nextRaw.remove(entry.key);
      } else {
        nextRaw[entry.key] = entry.value;
      }
    }

    if (nextRaw['agyTurbo'] != null && nextRaw['agyTurbo'] is! bool) {
      throw const BackendException('agyTurbo 必须为布尔值', status: 400, code: 'unsupported_setting');
    }
    if (mid == scribeId && nextRaw['agyTurbo'] == true) {
      throw const BackendException('书记员使用只读工作目录', status: 400, code: 'scribe_read_only');
    }
    if (nextModel != cur.model && !patch.containsKey('reasoningEffort')) {
      nextRaw.remove('reasoningEffort');
    }
    final opt = options(cur.vendor, nextModel);
    for (final (field, choices) in [
      ('reasoningEffort', opt.reasoningEfforts),
      ('accessMode', opt.accessModes),
      ('approvalPolicy', opt.approvalPolicies),
      ('approvalsReviewer', opt.approvalsReviewers),
      ('agyMode', opt.agyModes),
      ('dshApprovalPolicy', const ['ask', 'never']),
    ]) {
      final v = nextRaw[field];
      if (v != null && !choices.contains(v)) {
        throw BackendException('当前模型不支持此选项', status: 400, code: 'unsupported_setting', details: {'field': field, 'choices': choices});
      }
    }
    _settings['$roomId/$mid'] = (cur.revision + 1, nextRaw);
    final m = b._members[mid];
    if (m != null && nextModel != m.model) {
      b._members[mid] = m.copyWith(model: nextModel, modelVerified: false);
      b._emit(MemberChanged(b._members[mid]!));
    }
    final next = settings(roomId, mid);
    b._emit(AgentSettingsChanged(next));
    return next;
  }

  /// 项目内全部目录（项目相对路径），供演示的文件浏览与搜索使用。
  Set<String> directories(String projectId) => Set.of(_dirs[projectId] ?? const <String>{});

  DirListing listDirectory(String projectId, String path) {
    _project(projectId);
    final dirs = _dirs[projectId] ?? const <String>{};
    final base = path.replaceAll('\\', '/').split('/').where((s) => s.isNotEmpty).join('/');
    if (base.isNotEmpty && !dirs.contains(base)) {
      throw const BackendException('目录不存在', status: 404, code: 'directory_not_found');
    }
    final prefix = base.isEmpty ? '' : '$base/';
    final children = [
      for (final d in dirs)
        if (d.startsWith(prefix) && d.length > prefix.length && !d.substring(prefix.length).contains('/')) d,
    ]..sort();
    return DirListing(
      path: base,
      items: [for (final d in children) DirEntry(path: d, name: d.substring(prefix.length))],
    );
  }

  String makeDirectory(String projectId, String path) {
    _project(projectId);
    final norm = path.replaceAll('\\', '/').split('/').where((s) => s.isNotEmpty).join('/');
    if (norm.isEmpty || norm.split('/').contains('..')) {
      throw const BackendException('目录名无效', status: 400, code: 'invalid_path');
    }
    final dirs = _dirs.putIfAbsent(projectId, () => <String>{});
    if (dirs.contains(norm)) throw const BackendException('目录已存在', status: 409, code: 'already_exists');
    final parts = norm.split('/');
    for (var i = 1; i <= parts.length; i++) {
      dirs.add(parts.take(i).join('/'));
    }
    return norm;
  }
}

class _Seat {
  _Seat({this.session, this.evidence = 'configured', this.checkedAt, this.nativeMatches = false});

  /// 项目 ID；为 null 表示圆桌主项目。
  String? projectId;
  String sub = '';
  String? session;

  /// 厂商报告的原生目录；为 null 且 [nativeMatches] 时视为与配置一致。
  String? nativeCwd;
  bool nativeMatches;
  String evidence;
  DateTime? checkedAt;
  int version = 1;
}
