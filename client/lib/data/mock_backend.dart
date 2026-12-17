import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../core/format.dart';
import '../core/version.dart';
import 'autocomplete_models.dart';
import 'backend.dart';
import 'events.dart';
import 'mock_autocomplete.dart';
import 'mock_files.dart';
import 'mock_host_folders.dart';
import 'mock_process.dart';
import 'mock_seed.dart';
import 'models.dart';

part 'mock_members.dart';
part 'mock_collab.dart';
part 'mock_orchestrator.dart';

/// 本地模拟的群服务：完整演示共享 Git 多专题圆桌、会议桌跟踪面板、
/// 双轨时间对齐纪要（参会 AI 交接简报 || 轻量书记员客观纪要）、圆桌互评、接力与审批。
class MockBackend implements RoomBackend {
  // 演示模式的数据都在内存里，没有本机缓存。
  @override
  Future<RoomSnapshot?> cachedRoom(String roomId, {bool bounded = false}) async => null;
  @override
  Future<MessagesPage?> cachedMessages(String roomId, {String? before, int limit = 80}) async => null;
  @override
  Future<ProcessPanel?> cachedProcessPanel(String roomId, String turnKey) async => null;
  @override
  Future<ProcessStepPage?> cachedProcessSteps(String roomId, String turnKey, {int offset = 0, int limit = 200, String? fileFormat}) async =>
      null;
  @override
  Future<ProcessDetail?> cachedProcessDetail(
    String roomId,
    String turnKey,
    String stepId, {
    int offset = 0,
    int limit = 4096,
    int? generation,
  }) async =>
      null;
  @override
  Future<FilePreviewData?> cachedPreview(FilePreviewRequest request) async => null;

  MockBackend() {
    final seed = Seed();
    for (final m in seed.members()) {
      _members[m.id] = m;
    }
    _projects = seed.projects();
    for (final p in _projects) {
      _gitByProject[p.id] = p.git;
      for (final r in p.rooms) {
        _rooms[r.id] = r;
        _projectByRoom[r.id] = p.id;
        _projectPath[r.id] = p.path;
      }
    }
    _roster.seed(seed.base);
    _collab.seed(seed.base);
    _orch.seed(seed.base);
    _messages.addAll(seed.messages());
    _boards.addAll(seed.boards(_projects));
    _minutes.addAll(seed.minutes());
    _tasks['r-retry'] = seed.retryTask();
    _artifacts['r-retry'] = seed.retryArtifacts();
    _approvals['r-retry'] = [seed.seedApproval()];
    _questions.addAll(seed.questions());
    _approvalRules['r-retry/sol'] = const ApprovalRulesDoc(
      roomId: 'r-retry',
      memberId: 'sol',
      revision: 1,
      etag: '"rules-1"',
      rules: [
        ApprovalRule(id: 'rule-git-status', match: 'commandPrefix', decision: 'allow', prefix: ['git', 'status']),
      ],
      guards: _defaultGuards,
    );
    _seedProcesses();
  }

  final _events = StreamController<BackendEvent>.broadcast();
  final _rng = Random();
  final Map<String, Member> _members = {};
  late List<Project> _projects;
  final Map<String, GitState> _gitByProject = {};
  final Map<String, Room> _rooms = {};
  final Map<String, String> _projectByRoom = {};
  final Map<String, String> _projectPath = {};
  final Map<String, List<Message>> _messages = {};
  final _sendReceipts = <String, ({String signature, SendReceipt receipt})>{};
  final Map<String, TaskInfo> _tasks = {};
  final Map<String, BoardSnapshot> _boards = {};
  final Map<String, List<MinuteEntry>> _minutes = {};
  final Map<String, List<Artifact>> _artifacts = {};
  final Map<String, List<ApprovalRequest>> _approvals = {};
  final Map<String, List<QuestionRequest>> _questions = {};
  final Map<String, ApprovalRulesDoc> _approvalRules = {};
  final Map<String, RoomViewPrefs> _roomViews = {};
  final Map<String, Map<String, (AttachmentMeta, Uint8List)>> _attachments = {};
  final Map<String, Completer<String>> _approvalWaiters = {};
  final Map<String, Future<void>> _locks = {};
  final Map<String, int> _inflight = {};
  final Map<String, bool> _cancel = {};
  final _roomStops = <String, int>{};
  final Set<String> _alwaysAllow = {};
  final Map<String, _RelayRun> _relays = {};
  final MockAutocomplete _autocomplete = MockAutocomplete();
  ScribeInfo _scribe = const ScribeInfo();
  String? _activeRoom;
  bool _closed = false;
  Timer? _ambient;

  /// 回合过程（工具、计划、中途输出、审批、文件变更、用量），按 turnKey 记录。
  late final MockProcessStore _process = MockProcessStore(
    (room, key, member, state, revision, group, step, summary) => _emit(ProcessUpdated(
      roomId: room,
      turnKey: key,
      memberId: member,
      state: state,
      revision: revision,
      group: group,
      stepId: step,
      summary: summary,
    )),
  );

  /// approvalId → (turnKey, 审批步骤 ID)。
  final Map<String, (String, String)> _approvalSteps = {};

  /// 成员档案、圆桌席位（工作目录）与项目目录树。
  late final _MockRoster _roster = _MockRoster(this);

  /// 0.8 协作与主机运维模拟存储。
  late final _MockCollab _collab = _MockCollab(this);

  /// 0.9 圆桌指挥者模拟引擎。
  late final _MockOrchestrator _orch = _MockOrchestrator(this);

  @override
  bool get isDemo => true;

  @override
  Stream<BackendEvent> get events => _events.stream;

  // -------------------------------------------------------------------------
  // 连接
  // -------------------------------------------------------------------------

  @override
  Future<HostInfo> connect({void Function(ConnectStep step)? onStep}) async {
    for (final step in ConnectStep.values) {
      onStep?.call(step);
      await _sleep(240 + _rng.nextInt(220));
    }
    _ambient = Timer(const Duration(seconds: 24), _ambientMessage);
    return const HostInfo(
      name: '演示主机',
      version: 'room-server $kClientVersion（圆桌指挥者模拟）',
      runtimes: [
        'codex app-server 0.171.0-alpha.13.2',
        'agy acp 1.5.18',
        'dual-track-minutes · lightweight-scribe',
      ],
    );
  }

  @override
  Future<void> close() async {
    _closed = true;
    _ambient?.cancel();
    _ambient = null;
    _process.dispose();
    for (final w in _approvalWaiters.values) {
      if (!w.isCompleted) w.complete('reject_once');
    }
    _approvalWaiters.clear();
    if (!_events.isClosed) {
      unawaited(_events.close());
    }
  }

  @override
  Future<HostCapabilities> capabilities() async => const HostCapabilities(
        features: {
          'projects.sharedWrites',
          'project.init',
          'rounds.flow',
          'turns.fileEvidence',
          'turns.activitySummary',
          'turns.detailGeneration',
          'turns.phase',
          'turns.cancelQueued',
          'files.browse',
          'files.revealLocal',
          'artifacts.preview',
          'preview.raster',
          'autocomplete',
          'agy.turbo',
          'agy.richOptions',
          'messages.rounds',
          'messages.deltaOffset',
          'messagePatch.toolCall',
          'messageEvents.live',
          'rooms.view',
          'rooms.search',
          'search.background',
          'messages.attachments',
          'workspaces.batchVerify',
          'workspaces.restoreSession',
          'snapshot.v2',
          'snapshot.timeline',
          'approvals.rules',
          'questions',
          'discussion.signal',
          'board.expectedVersion',
          'board.collaboration',
          'board.acceptanceGate',
          'plans.gate',
          'reviews',
          'turn.context',
          'turns.steer',
          'attention',
          'rooms.fork',
          'workspaces.worktree',
          'rooms.memory',
          'rooms.warm',
          'host.diagnostics',
          'host.health',
          'host.settings',
          'host.storage',
          'host.usage',
          'runtimes.acpProfiles',
          'runtimes.deepseek',
          'host.automations',
          'orchestrator.v1',
          'orchestrator.controls',
          'orchestrator.multiRun',
          'orchestrator.checkIds',
          'members.aliases',
          'members.agentPage',
          'members.calls',
          'members.callsToggle',
          'rooms.stopAll',
          'messages.recall',
          'messages.delete',
          'rooms.tokenUsage',
          'host.ultraMode',
        },
        localClient: true,
        projectsHome: r'D:\work\Agents Projects',
        defaultBranch: 'main',
      );

  @override
  Future<int> ping() async {
    await _sleep(4);
    return 14 + _rng.nextInt(24);
  }

  @override
  Future<List<Member>> listMembers() async => _members.values.toList();

  @override
  Future<List<Project>> listProjects() async => [
        for (final p in _projects)
          Project(
            id: p.id,
            name: p.name,
            path: p.path,
            git: _gitByProject[p.id] ?? p.git,
            rooms: [for (final r in p.rooms) _rooms[r.id] ?? r],
          ),
      ];

  @override
  Future<RoomSnapshot> loadRoom(String roomId, {bool bounded = false}) async {
    await _sleep(180 + _rng.nextInt(140));
    final room = _rooms[roomId];
    if (room == null) throw BackendException('群不存在：$roomId', status: 404);
    final pid = _projectByRoom[roomId] ?? room.projectId;
    final git = _gitByProject[pid] ?? const GitState();
    final board = (_boards[roomId] ??
            BoardSnapshot(
              roomId: roomId,
              projectId: pid,
              goal: room.name,
              git: git,
              updatedAt: DateTime.now(),
            ))
        .copyWith(git: git);
    _boards[roomId] = board;
    final allMsgs = List.of(_messages[roomId] ?? const <Message>[]);
    final msgs = bounded && allMsgs.length > 80 ? allMsgs.sublist(allMsgs.length - 80) : allMsgs;
    return RoomSnapshot(
      room: room,
      members: [
        for (final id in room.memberIds)
          if (_members[id] case final m?) m.copyWith(workspace: _roster.workspace(roomId, id)),
      ],
      messages: msgs,
      task: _tasks[roomId],
      board: board,
      minutes: List.of(_minutes[roomId] ?? const []),
      artifacts: List.of(_artifacts[roomId] ?? const []),
      approvals: List.of(_approvals[roomId] ?? const []),
      questions: List.of(_questions[roomId] ?? const []),
      view: bounded ? _roomViews[roomId] ?? const RoomViewPrefs() : null,
      roundsPage: bounded ? _roundPage(roomId, limit: 30) : null,
      activeRuns: [for (final r in (_orch.runsByRoom[roomId] ?? const <OrchestratorRun>[]).take(10)) r.toSummary()],
    );
  }

  @override
  Future<void> forgetDevice() async {
    await _sleep(40);
  }

  @override
  Future<Message> getMessage(String roomId, String messageId) async {
    await _sleep(20);
    final m = _find(roomId, messageId);
    if (m == null) throw const BackendException('消息不存在', status: 404);
    return m;
  }

  @override
  Future<MessagesPage> listMessages(
    String roomId, {
    List<String>? authorIds,
    String? kind,
    String? roundId,
    String? before,
    String? after,
    String? around,
    int limit = 80,
    bool includeRoots = false,
  }) async {
    await _sleep(25);
    final all = List.of(_messages[roomId] ?? const <Message>[]);
    if (around != null && around.isNotEmpty) {
      final idx = all.indexWhere((m) => m.id == around);
      if (idx < 0) return const MessagesPage();
      final half = limit ~/ 2;
      final start = max(0, idx - half);
      final end = min(all.length, start + limit);
      final slice = all.sublist(start, end);
      return MessagesPage(
        items: slice,
        nextBefore: start > 0 ? slice.first.id : null,
        nextAfter: end < all.length ? slice.last.id : null,
      );
    }
    Iterable<Message> filtered = all;
    if (roundId != null && roundId.isNotEmpty) {
      final rIds = _roundIdsOf(all, roundId);
      filtered = filtered.where((m) => rIds.contains(m.id));
    }
    if (kind != null && kind.isNotEmpty) {
      filtered = filtered.where((m) => m.kind.name == kind);
    }
    final authorSet = authorIds == null || authorIds.isEmpty ? null : authorIds.toSet();
    if (authorSet != null) {
      final matched = filtered.where((m) => !m.isEvent && authorSet.contains(m.authorId)).toList();
      if (includeRoots) {
        final keep = <String>{for (final m in matched) m.id};
        for (final m in matched) {
          final rootId = _rootIdOf(all, m);
          if (rootId != null) keep.add(rootId);
        }
        filtered = all.where((m) => keep.contains(m.id));
      } else {
        filtered = matched;
      }
    }
    final list = filtered.toList();
    if (before != null && before.isNotEmpty) {
      final idx = list.indexWhere((m) => m.id == before);
      final end = idx < 0 ? list.length : idx;
      final start = max(0, end - limit);
      final slice = list.sublist(start, end);
      return MessagesPage(
        items: slice,
        nextBefore: start > 0 && slice.isNotEmpty ? slice.first.id : null,
      );
    }
    if (after != null && after.isNotEmpty) {
      final idx = list.indexWhere((m) => m.id == after);
      final start = idx < 0 ? 0 : idx + 1;
      final end = min(list.length, start + limit);
      final slice = list.sublist(start, end);
      return MessagesPage(
        items: slice,
        nextAfter: end < list.length && slice.isNotEmpty ? slice.last.id : null,
      );
    }
    final start = max(0, list.length - limit);
    final slice = list.sublist(start);
    return MessagesPage(
      items: slice,
      nextBefore: start > 0 && slice.isNotEmpty ? slice.first.id : null,
    );
  }

  Set<String> _roundIdsOf(List<Message> all, String roundId) {
    final ids = <String>{roundId};
    var changed = true;
    while (changed) {
      changed = false;
      for (final m in all) {
        if (ids.contains(m.id)) continue;
        if (m.roundId == roundId || (m.replyToId != null && ids.contains(m.replyToId))) {
          ids.add(m.id);
          changed = true;
        }
      }
    }
    return ids;
  }

  String? _rootIdOf(List<Message> all, Message m) {
    if (m.roundId != null) return m.roundId;
    var cur = m;
    final seen = <String>{cur.id};
    while (cur.replyToId != null) {
      final parent = all.where((x) => x.id == cur.replyToId).firstOrNull;
      if (parent == null || !seen.add(parent.id)) break;
      if (parent.isUser && !parent.isEvent) return parent.id;
      cur = parent;
    }
    return cur.isUser ? cur.id : null;
  }

  @override
  Future<RoundsPage> listRounds(String roomId, {String? before, int limit = 30}) async {
    await _sleep(25);
    return _roundPage(roomId, before: before, limit: limit);
  }

  RoundsPage _roundPage(String roomId, {String? before, required int limit}) {
    final all = _messages[roomId] ?? const <Message>[];
    final summaries = <RoundSummary>[];
    final grouped = <String, List<Message>>{};
    final order = <String>[];
    String? curRoot;
    for (final m in all) {
      if (m.isUser && !m.isEvent) {
        curRoot = m.roundId ?? m.id;
        if (!grouped.containsKey(curRoot)) order.add(curRoot);
        (grouped[curRoot] ??= []).add(m);
      } else {
        final rid = m.roundId ?? curRoot ?? 'round:${m.id}';
        if (!grouped.containsKey(rid)) order.add(rid);
        (grouped[rid] ??= []).add(m);
      }
    }
    for (final rid in order) {
      final list = grouped[rid]!;
      final root = list.firstWhere((m) => m.id == rid || m.isUser, orElse: () => list.first);
      final replies = list.where((m) => !m.isEvent && m.id != root.id).toList();
      final last = replies.lastOrNull ?? list.last;
      summaries.add(RoundSummary(
        id: rid,
        roomId: roomId,
        mode: SendMode.values.asNameMap()[root.meta['mode']] ?? SendMode.direct,
        recipients: root.to,
        authors: [...{for (final r in replies) r.authorId}],
        messageCount: list.length,
        replyCount: replies.length,
        startedAt: root.createdAt,
        lastAt: last.createdAt,
        state: list.any((m) => m.isStreaming) ? 'active' : 'done',
        lastMessageId: last.id,
        lastAuthorId: last.authorId,
        lastExcerpt: _firstLine(last.body, max: 60),
      ));
    }
    var end = summaries.length;
    if (before != null && before.isNotEmpty) {
      final idx = summaries.indexWhere((r) => r.id == before);
      if (idx >= 0) end = idx;
    }
    final start = max(0, end - limit);
    final slice = summaries.sublist(start, end);
    return RoundsPage(items: slice, nextBefore: start > 0 && slice.isNotEmpty ? slice.first.id : null);
  }

  @override
  Future<RoomViewPrefs> getRoomView(String roomId) async {
    await _sleep(15);
    return _roomViews[roomId] ?? const RoomViewPrefs();
  }

  @override
  Future<RoomViewPrefs> patchRoomView(String roomId, Json patch) async {
    await _sleep(15);
    final cur = _roomViews[roomId] ?? const RoomViewPrefs();
    final next = RoomViewPrefs(
      authorFilter: patch['authorFilter'] is List
          ? (patch['authorFilter'] as List).map((e) => e.toString()).toList()
          : cur.authorFilter,
      showEvents: patch['showEvents'] is bool ? patch['showEvents'] as bool : cur.showEvents,
      rounds: patch['rounds'] is Map
          ? {...cur.rounds, ...(patch['rounds'] as Map).map((k, v) => MapEntry(k.toString(), v == true))}
          : cur.rounds,
    );
    _roomViews[roomId] = next;
    return next;
  }

  @override
  Future<SearchResult> searchRoom(
    String roomId,
    String query, {
    List<String> scopes = const ['messages', 'process'],
    List<String>? authorIds,
    int limit = 20,
  }) async {
    await _sleep(35);
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty) return const SearchResult();
    final authorSet = authorIds == null || authorIds.isEmpty ? null : authorIds.toSet();
    final hits = <SearchHit>[];
    if (scopes.contains('messages')) {
      for (final m in (_messages[roomId] ?? const <Message>[]).reversed) {
        if (m.isEvent) continue;
        if (authorSet != null && !authorSet.contains(m.authorId)) continue;
        final lower = m.body.toLowerCase();
        final idx = lower.indexOf(needle);
        if (idx < 0) continue;
        final start = max(0, idx - 24);
        final end = min(m.body.length, idx + needle.length + 48);
        final snippet = m.body.substring(start, end).replaceAll('\n', ' ');
        final rel = idx - start;
        hits.add(SearchHit(
          scope: 'messages',
          messageId: m.id,
          authorId: m.authorId,
          createdAt: m.createdAt,
          snippet: snippet,
          highlights: [(rel, rel + needle.length)],
        ));
        if (hits.length >= limit) break;
      }
    }
    if (scopes.contains('process') && hits.length < limit) {
      for (final m in (_messages[roomId] ?? const <Message>[]).reversed) {
        final key = m.processRef?.turnKey;
        if (key == null || !_process.has(key)) continue;
        if (authorSet != null && !authorSet.contains(m.authorId)) continue;
        final steps = _process.steps(key, limit: 200).items;
        for (final s in steps) {
          final text = '${s.title} ${s.preview ?? ''}';
          final lower = text.toLowerCase();
          final idx = lower.indexOf(needle);
          if (idx < 0) continue;
          final start = max(0, idx - 20);
          final end = min(text.length, idx + needle.length + 44);
          final snippet = text.substring(start, end).replaceAll('\n', ' ');
          final rel = idx - start;
          hits.add(SearchHit(
            scope: 'process',
            messageId: m.id,
            turnKey: key,
            stepId: s.id,
            authorId: m.authorId,
            createdAt: s.startedAt ?? m.createdAt,
            snippet: snippet,
            highlights: [(rel, rel + needle.length)],
          ));
          if (hits.length >= limit) break;
        }
        if (hits.length >= limit) break;
      }
    }
    return SearchResult(items: hits, indexingPending: 0);
  }

  @override
  Future<AttachmentMeta> uploadAttachment(String roomId, String filename, Uint8List bytes) async {
    await _sleep(60);
    final id = newId('att');
    final ext = filename.contains('.') ? filename.split('.').last.toLowerCase() : '';
    final mime = switch (ext) {
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'bmp' => 'image/bmp',
      'webp' => 'image/webp',
      'pdf' => 'application/pdf',
      'md' => 'text/markdown',
      'json' => 'application/json',
      _ => 'text/plain',
    };
    final meta = AttachmentMeta(
      id: id,
      roomId: roomId,
      name: filename,
      size: bytes.length,
      mime: mime,
      createdAt: DateTime.now(),
    );
    (_attachments[roomId] ??= {})[id] = (meta, bytes);
    return meta;
  }

  @override
  Future<AttachmentMeta> getAttachment(String roomId, String attachmentId) async {
    await _sleep(15);
    final rec = _attachments[roomId]?[attachmentId];
    if (rec == null) throw const BackendException('附件不存在', status: 404);
    return rec.$1;
  }

  @override
  Future<void> deleteAttachment(String roomId, String attachmentId) async {
    await _sleep(15);
    _attachments[roomId]?.remove(attachmentId);
  }

  @override
  Future<FilePreviewData> previewAttachment(String roomId, String attachmentId, {int page = 0, int offset = 0, int limit = 40, int? line}) async {
    await _sleep(30);
    final rec = _attachments[roomId]?[attachmentId];
    if (rec == null) throw const BackendException('附件不存在', status: 404);
    final (meta, bytes) = rec;
    if (meta.mime.startsWith('image/')) {
      return FilePreviewData(
        name: meta.name,
        kind: 'image',
        mime: meta.mime,
        size: meta.size,
      );
    }
    final text = utf8.decode(bytes, allowMalformed: true);
    return _textPreview(meta.name, text, offset, line, mime: meta.mime);
  }

  @override
  Future<Uint8List> renderAttachment(String roomId, String attachmentId, {int page = 0, int edge = 1024}) async {
    await _sleep(25);
    final rec = _attachments[roomId]?[attachmentId];
    if (rec == null) throw const BackendException('附件不存在', status: 404);
    if (!rec.$1.mime.startsWith('image/')) {
      throw const BackendException('演示模式该附件不支持光栅化预览', status: 415);
    }
    return rec.$2;
  }

  @override
  Future<(Uint8List bytes, String filename)> downloadAttachment(String roomId, String attachmentId) async {
    await _sleep(25);
    final rec = _attachments[roomId]?[attachmentId];
    if (rec == null) throw const BackendException('附件不存在', status: 404);
    return (rec.$2, rec.$1.name);
  }

  @override
  Future<void> markRead(String roomId) async {
    _activeRoom = roomId;
    final room = _rooms[roomId];
    if (room != null && room.unread > 0) {
      _rooms[roomId] = room.copyWith(unread: 0);
      _emit(RoomChanged(_rooms[roomId]!));
    }
  }

  static const _defaultGuards = [
    ApprovalGuard(id: 'protected_write', text: '拒绝工作目录越界、向项目外写入及修改 .git 内部文件。'),
    ApprovalGuard(id: 'force_push', text: '拒绝强制 Git 推送（包括强制更新 refspec）。'),
    ApprovalGuard(id: 'protected_git', text: '拒绝通过删除命令移除 .git 元数据。'),
  ];

  // -------------------------------------------------------------------------
  // 一项目多专题圆桌、跟踪面板、双轨纪要与共享 Git 状态
  // -------------------------------------------------------------------------

  @override
  Future<Project> openProject(String path, {String? name}) async {
    await _sleep(140);
    final norm = path.trim().replaceAll('/', '\\').replaceAll(RegExp(r'\\+$'), '');
    if (norm.isEmpty) throw const BackendException('请填写项目目录路径', status: 400);
    final existing = _projects.where((p) => p.path.toLowerCase() == norm.toLowerCase()).firstOrNull;
    if (existing != null) return existing;
    return _createMockProject(
      path: norm,
      name: (name != null && name.trim().isNotEmpty) ? name.trim() : norm.split('\\').where((e) => e.isNotEmpty).last,
      branch: 'main',
      initialized: false,
    );
  }

  @override
  Future<({Project project, bool initialized})> initProject({
    String? name,
    String? path,
    String initialBranch = 'main',
    bool allowNonEmpty = false,
  }) async {
    await _sleep(180);
    final cleanName = (name ?? '').trim();
    final cleanPath = (path ?? '').trim().replaceAll('/', '\\').replaceAll(RegExp(r'\\+$'), '');
    if (cleanName.isEmpty && cleanPath.isEmpty) {
      throw const BackendException('请填写项目名称或目标路径', status: 400);
    }
    final resolvedPath = cleanPath.isNotEmpty ? cleanPath : 'D:\\work\\Agents Projects\\$cleanName';
    final resolvedName = cleanName.isNotEmpty
        ? cleanName
        : resolvedPath.split('\\').where((e) => e.isNotEmpty).last;
    final existing = _projects.where((p) => p.path.toLowerCase() == resolvedPath.toLowerCase()).firstOrNull;
    if (existing != null) {
      if (!allowNonEmpty) {
        throw const BackendException('目标目录已存在且非空，可勾选允许原地初始化或更换目录', status: 409, code: 'directory_not_empty');
      }
      return (project: existing, initialized: false);
    }
    final project = _createMockProject(
      path: resolvedPath,
      name: resolvedName,
      branch: initialBranch.trim().isEmpty ? 'main' : initialBranch.trim(),
      initialized: true,
    );
    return (project: project, initialized: true);
  }

  Project _createMockProject({
    required String path,
    required String name,
    required String branch,
    required bool initialized,
  }) {
    final pid = newId('p');
    final rid = newId('r');
    final now = DateTime.now();
    final members = ['astra', 'carbon', 'sol'];
    final git = GitState(branch: branch, dirtyCount: 0, lastCommit: initialized ? 'init 初始提交' : 'HEAD', updatedAt: now);
    final room = Room(
      id: rid,
      projectId: pid,
      name: '默认圆桌',
      memberIds: members,
      sessions: {for (final m in members) m: 'sess_${m}_${rid.substring(rid.length - 6)}'},
      lastPreview: initialized ? '已初始化 Git 仓库（$branch）并建立默认圆桌' : '已接入项目 $name',
      lastAt: now,
    );
    final project = Project(id: pid, name: name, path: path, rooms: [room], git: git);
    _projects = [..._projects, project];
    _gitByProject[pid] = git;
    _rooms[rid] = room;
    _projectByRoom[rid] = pid;
    _projectPath[rid] = path;
    _boards[rid] = BoardSnapshot(roomId: rid, projectId: pid, goal: '$name · 默认圆桌', git: git, updatedAt: now);
    _messages[rid] = [
      Message(
        id: newId('e'),
        roomId: rid,
        authorId: systemId,
        createdAt: now,
        kind: MessageKind.event,
        body: initialized ? '已创建并初始化项目「$name」（分支 $branch）' : '已打开项目「$name」（$path）',
        meta: const {'type': 'project.opened'},
      ),
    ];
    _minutes[rid] = const [];
    _emit(ProjectChanged(project));
    return project;
  }

  @override
  Future<Room> createRoom(String projectId, {required String name, required List<String> memberIds, String goal = ''}) async {
    await _sleep(120);
    final pi = _projects.indexWhere((p) => p.id == projectId);
    if (pi < 0) throw BackendException('项目不存在：$projectId', status: 404);
    final proj = _projects[pi];
    final rid = newId('r');
    final members = memberIds.isEmpty ? const ['astra', 'carbon', 'sol'] : memberIds;
    final room = Room(
      id: rid,
      projectId: projectId,
      name: name.trim(),
      memberIds: members,
      sessions: {for (final m in members) m: 'sess_${m}_${rid.substring(rid.length - 6)}'},
      lastPreview: '新专题圆桌已就绪 · 共用 ${proj.name} 的 Git 仓库',
      lastAt: DateTime.now(),
    );
    _rooms[rid] = room;
    _projectByRoom[rid] = projectId;
    _projectPath[rid] = proj.path;
    _projects = [
      for (var i = 0; i < _projects.length; i++) i == pi ? proj.copyWith(rooms: [...proj.rooms, room]) : _projects[i],
    ];
    final git = _gitByProject[projectId] ?? proj.git;
    final now = DateTime.now();
    _boards[rid] = BoardSnapshot(
      roomId: rid,
      projectId: projectId,
      goal: goal.trim().isEmpty ? name.trim() : goal.trim(),
      git: git,
      updatedAt: now,
      items: [
        BoardItem(
          id: newId('bi'),
          roomId: rid,
          title: '明确「${name.trim()}」议题边界与验收标准',
          status: BoardItemStatus.todo,
          ownerId: members.first,
          summary: '共用项目分支 ${git.branch}，并行可写协作',
          priority: 2,
          updatedBy: userId,
          updatedAt: now,
        ),
      ],
    );
    _messages[rid] = [
      Message(
        id: newId('e'),
        roomId: rid,
        authorId: systemId,
        createdAt: now,
        kind: MessageKind.event,
        body: '已创建专题圆桌「${room.name}」· 共用 ${proj.name}（${git.branch}）· 双轨纪要已就绪',
        meta: const {'type': 'room.created'},
      ),
    ];
    _minutes[rid] = [
      MinuteEntry(
        id: newId('min'),
        roomId: rid,
        seq: 1,
        milestoneId: newId('ms'),
        alignedAt: now,
        track: MinuteTrack.scribe,
        kind: MinuteKind.decision,
        authorId: scribeId,
        title: '新专题圆桌建档 · 共享 Git ${git.branch}',
        bullets: [
          '议题：${goal.trim().isEmpty ? name.trim() : goal.trim()}',
          '参会成员：${members.map(_name).join('、')}；各成员已分配独立会话 ID',
        ],
        gitRef: git.lastCommit.isEmpty ? null : git.lastCommit,
        createdAt: now,
      ),
    ];
    _emit(RoomChanged(room));
    return room;
  }

  @override
  Future<BoardSnapshot> upsertBoardItem(
    String roomId, {
    String? id,
    required String title,
    required BoardItemStatus status,
    String? ownerId,
    String summary = '',
    int? expectedVersion,
    List<String>? dependsOn,
    List<String>? paths,
    AcceptanceSpec? acceptance,
  }) async {
    await _sleep(60);
    final snap = _ensureBoard(roomId);
    final now = DateTime.now();
    final items = List.of(snap.items);
    final idx = id == null ? -1 : items.indexWhere((x) => x.id == id);
    if (idx < 0) {
      items.insert(
        0,
        BoardItem(
          id: id ?? newId('bi'),
          roomId: roomId,
          title: title,
          status: status,
          ownerId: ownerId,
          summary: summary,
          priority: 2,
          dependsOn: dependsOn ?? const [],
          paths: paths ?? const [],
          acceptance: acceptance,
          updatedBy: userId,
          updatedAt: now,
        ),
      );
    } else {
      final old = items[idx];
      if (expectedVersion != null && expectedVersion != old.version) {
        throw BackendException(
          '工作项版本冲突：当前版本 v${old.version}',
          status: 409,
          code: 'board_version_conflict',
          details: {'currentVersion': old.version},
        );
      }
      items[idx] = old.copyWith(
        title: title,
        status: status,
        ownerId: ownerId ?? old.ownerId,
        summary: summary.isEmpty ? old.summary : summary,
        dependsOn: dependsOn ?? old.dependsOn,
        paths: paths ?? old.paths,
        acceptance: acceptance ?? old.acceptance,
        updatedBy: userId,
        updatedAt: now,
        version: old.version + 1,
      );
    }
    final next = snap.copyWith(items: items, updatedAt: now, version: snap.version + 1);
    _boards[roomId] = next;
    _emit(BoardChanged(next));
    return next;
  }

  @override
  Future<BoardSnapshot> setBoardFocus(
    String roomId, {
    String? goal,
    String? focusItemId,
    int? expectedVersion,
  }) async {
    await _sleep(40);
    final snap = _ensureBoard(roomId);
    if (expectedVersion != null && expectedVersion != snap.version) {
      throw BackendException(
        '看板版本已变更（当前 v${snap.version}），请刷新后重试',
        status: 409,
        code: 'board_version_conflict',
        details: {'currentVersion': snap.version},
      );
    }
    final next = snap.copyWith(
      goal: goal ?? snap.goal,
      focusItemId: focusItemId,
      updatedAt: DateTime.now(),
      version: snap.version + 1,
    );
    _boards[roomId] = next;
    _emit(BoardChanged(next));
    return next;
  }

  @override
  Future<MinutesPage> listMinutes(String roomId, {String? before, int limit = 50}) =>
      _listMinutes(roomId, before: before, limit: limit);

  @override
  Future<ArtifactsPage> listArtifacts(String roomId, {int offset = 0, int limit = 50}) =>
      _listArtifacts(roomId, offset: offset, limit: limit);

  @override
  Future<Artifact> getArtifact(String roomId, String artifactId) => _getArtifact(roomId, artifactId);

  @override
  Future<ApprovalsPage> listApprovals(String roomId, {String? state, String? before, int limit = 40}) =>
      _listApprovals(roomId, state: state, before: before, limit: limit);

  @override
  Future<ApprovalRequest> getApproval(String roomId, String approvalId) => _getApproval(roomId, approvalId);

  @override
  Future<AttentionFeed> getAttention({String? roomId}) => _getAttention(roomId: roomId);

  @override
  Future<void> ackAttention(String roomId, String attentionId) => _ackAttention(roomId, attentionId);

  @override
  Future<TurnContext> turnContext(String roomId, String turnKey) => _turnContext(roomId, turnKey);

  @override
  Future<SteerReceipt> steerMember(
    String roomId,
    String memberId, {
    required String turnKey,
    required String text,
    String? clientMessageId,
  }) =>
      _steerMember(roomId, memberId, turnKey: turnKey, text: text, clientMessageId: clientMessageId);

  @override
  Future<ManualReply> submitManualReply(
    String roomId,
    String memberId, {
    required String turnKey,
    required String body,
    bool dryRun = false,
    bool deliver = true,
    List<String>? handoffTo,
    String? handoffNote,
    CallIntent? handoffIntent,
    Json? report,
  }) async =>
      throw const BackendException('演示模式没有人工席位的回合，请连接宿主后使用', code: 'not_supported');

  @override
  Future<List<WorkPlan>> listPlans(String roomId) => _listPlans(roomId);

  @override
  Future<WorkPlan> resolvePlan(String planId, {required String decision, Object? comments, int? expectedVersion}) =>
      _resolvePlan(planId, decision: decision, comments: comments, expectedVersion: expectedVersion);

  @override
  Future<List<CodeReview>> listReviews(String roomId) => _listReviews(roomId);

  @override
  Future<CodeReview> startReview(
    String roomId, {
    required String reviewerId,
    required Object target,
    List<String> focus = const [],
  }) =>
      _startReview(roomId, reviewerId: reviewerId, target: target, focus: focus);

  @override
  Future<CodeReview> getReview(String roomId, String reviewId) => _getReview(roomId, reviewId);

  @override
  Future<List<ReviewComment>> listArtifactComments(String roomId, String artifactId) =>
      _listArtifactComments(roomId, artifactId);

  @override
  Future<ReviewComment> postArtifactComment(String roomId, String artifactId, ReviewComment comment) =>
      _postArtifactComment(roomId, artifactId, comment);

  @override
  Future<void> forwardReviewComments(String roomId, String reviewId, List<String> commentIds) =>
      _forwardReviewComments(roomId, reviewId, commentIds);

  @override
  Future<ForkReceipt> forkRoom(
    String roomId, {
    required String fromMessageId,
    required String name,
    String? clientRequestId,
  }) =>
      _forkRoom(roomId, fromMessageId: fromMessageId, name: name, clientRequestId: clientRequestId);

  @override
  Future<WorktreeMerge> previewWorktreeMerge(String roomId, String memberId) =>
      _previewWorktreeMerge(roomId, memberId);

  @override
  Future<WorktreeMerge> mergeWorktree(String roomId, String memberId, {String action = 'merge'}) =>
      _mergeWorktree(roomId, memberId, action: action);

  @override
  Future<RoomMemory> getRoomMemory(String roomId) => _getRoomMemory(roomId);

  @override
  Future<RoomMemory> putRoomMemory(String roomId, {required String markdown, required String etag}) =>
      _putRoomMemory(roomId, markdown: markdown, etag: etag);

  @override
  Future<List<MemoryProposal>> listMemoryProposals(String roomId) => _listMemoryProposals(roomId);

  @override
  Future<void> resolveMemoryProposal(String roomId, String proposalId, {required String decision}) =>
      _resolveMemoryProposal(roomId, proposalId, decision: decision);

  @override
  Future<List<WarmSeatResult>> warmRoom(String roomId, {List<String>? memberIds}) =>
      _warmRoom(roomId, memberIds: memberIds);

  @override
  Future<HostDiagnostics> hostDiagnostics() => _hostDiagnostics();

  @override
  Future<HostHealth> hostHealth() => _hostHealth();

  @override
  Future<HostSettingsDoc> hostSettings() => _hostSettings();

  @override
  Future<HostSettingsDoc> patchHostSettings(Json patch, {required String etag}) =>
      _patchHostSettings(patch, etag: etag);

  @override
  Future<HostStorage> hostStorage() => _hostStorage();

  @override
  Future<UsageReport> usageReport({String? roomId, String? runId, String? from, String? to}) =>
      _usageReport(roomId: roomId, runId: runId, from: from, to: to);

  @override
  Future<List<AcpProfile>> listAcpProfiles() => _listAcpProfiles();

  @override
  Future<AcpProfile> createAcpProfile(Json body) => _createAcpProfile(body);

  @override
  Future<AcpProfile> updateAcpProfile(String id, Json body, {required String etag}) =>
      _updateAcpProfile(id, body, etag: etag);

  @override
  Future<void> deleteAcpProfile(String id, {required String etag}) => _deleteAcpProfile(id, etag: etag);

  @override
  Future<List<AutomationRule>> listAutomations() => _listAutomations();

  @override
  Future<AutomationRule> createAutomation(Json body) => _createAutomation(body);

  @override
  Future<AutomationRule> updateAutomation(String id, Json body, {required String etag}) =>
      _updateAutomation(id, body, etag: etag);

  @override
  Future<void> deleteAutomation(String id, {required String etag}) => _deleteAutomation(id, etag: etag);

  @override
  Future<ProactiveConfig> getProactive(String roomId) => _getProactive(roomId);

  @override
  Future<ProactiveConfig> setProactive(String roomId, String mode, {required String etag}) =>
      _setProactive(roomId, mode, etag: etag);

  @override
  Future<List<ProactiveSuggestion>> listSuggestions(String roomId) => _listSuggestions(roomId);

  @override
  Future<ProactiveSuggestion> reviewSuggestion(String roomId, String suggestionId) =>
      _reviewSuggestion(roomId, suggestionId);

  @override
  Future<RunsPage> listRuns(String roomId, {String state = 'all', int limit = 30, String? before}) =>
      _listRuns(roomId, state: state, limit: limit, before: before);

  @override
  Future<OrchestratorRun> getRun(String roomId, String runId) => _getRun(roomId, runId);

  @override
  Future<RunLogsPage> listRunLogs(String roomId, String runId, {int limit = 100, int? beforeSeq, String? kind}) =>
      _listRunLogs(roomId, runId, limit: limit, beforeSeq: beforeSeq, kind: kind);

  @override
  Future<RunUsageReport> getRunUsage(String roomId, String runId) => _getRunUsage(roomId, runId);

  @override
  Future<OrchestratorRun> confirmRun(
    String roomId,
    String runId, {
    required String etag,
    Map<String, String>? answers,
    List<String>? checkIds,
    List<Json>? approvedCheckGrants,
    WorktreeMode? worktreeMode,
  }) =>
      _confirmRun(
        roomId,
        runId,
        etag: etag,
        answers: answers,
        checkIds: checkIds,
        approvedCheckGrants: approvedCheckGrants,
        worktreeMode: worktreeMode,
      );

  @override
  Future<OrchestratorRun> pauseRun(String roomId, String runId, {required String etag, String? reason}) =>
      _pauseRun(roomId, runId, etag: etag, reason: reason);

  @override
  Future<OrchestratorRun> resumeRun(String roomId, String runId, {required String etag}) =>
      _resumeRun(roomId, runId, etag: etag);

  @override
  Future<OrchestratorRun> stopRun(
    String roomId,
    String runId, {
    required String etag,
    String? reason,
    bool cancelActiveTurns = true,
  }) =>
      _stopRun(roomId, runId, etag: etag, reason: reason, cancelActiveTurns: cancelActiveTurns);

  @override
  Future<OrchestratorRun> patchRunPlan(
    String roomId,
    String runId, {
    required String planEtag,
    required List<PlanPatchOp> ops,
    String? note,
  }) =>
      _patchRunPlan(roomId, runId, planEtag: planEtag, ops: ops, note: note);

  @override
  Future<({OrchestratorRun run, OrchestratorTaskRun task})> runTaskAction(
    String roomId,
    String runId,
    String taskId, {
    required String etag,
    required String action,
    required int iteration,
    int? attempt,
    String? ownerId,
    String? instruction,
    String? reason,
  }) =>
      _runTaskAction(
        roomId,
        runId,
        taskId,
        etag: etag,
        action: action,
        iteration: iteration,
        attempt: attempt,
        ownerId: ownerId,
        instruction: instruction,
        reason: reason,
      );

  @override
  Future<({OrchestratorRun run, RunUserItem item})> answerRunUserItem(
    String roomId,
    String runId, {
    required String etag,
    required String userItemId,
    String? text,
    String? option,
    bool? approve,
    int? extendTurns,
    int? extendMinutes,
    int? extendIterations,
  }) =>
      _answerRunUserItem(
        roomId,
        runId,
        etag: etag,
        userItemId: userItemId,
        text: text,
        option: option,
        approve: approve,
        extendTurns: extendTurns,
        extendMinutes: extendMinutes,
        extendIterations: extendIterations,
      );

  @override
  Future<RunWorktreeMergeReceipt> mergeRunWorktrees(
    String roomId,
    String runId, {
    required String etag,
    String action = 'preview',
    String target = 'integration',
    String? memberId,
  }) =>
      _mergeRunWorktrees(roomId, runId, etag: etag, action: action, target: target, memberId: memberId);

  @override
  Future<OrchestratorRun> syncRunToMemory(
    String roomId,
    String runId, {
    required String etag,
    String mode = 'propose',
    String? markdown,
  }) =>
      _syncRunToMemory(roomId, runId, etag: etag, mode: mode, markdown: markdown);

  @override
  Future<RoomOrchestratorSettings> getRoomOrchestratorSettings(String roomId) =>
      _getRoomOrchestratorSettings(roomId);

  @override
  Future<RoomOrchestratorSettings> patchRoomOrchestratorSettings(
    String roomId,
    Json patch, {
    required String etag,
  }) =>
      _patchRoomOrchestratorSettings(roomId, patch, etag: etag);

  @override
  Future<OrchestratorHabits> getOrchestratorHabits({String? roomId}) => _getOrchestratorHabits(roomId: roomId);

  @override
  Future<OrchestratorHabits> putOrchestratorHabits(
    String markdown, {
    String? roomId,
    required String etag,
  }) =>
      _putOrchestratorHabits(markdown, roomId: roomId, etag: etag);

  @override
  Future<List<HabitSuggestion>> listHabitSuggestions({String? roomId, String state = 'pending'}) =>
      _listHabitSuggestions(roomId: roomId, state: state);

  @override
  Future<HabitSuggestion> resolveHabitSuggestion(
    String suggestionId, {
    required String decision,
    String? scope,
  }) =>
      _resolveHabitSuggestion(suggestionId, decision: decision, scope: scope);

  @override
  Future<List<OrchestratorTemplate>> listOrchestratorTemplates({String? roomId}) =>
      _listOrchestratorTemplates(roomId: roomId);

  @override
  Future<OrchestratorTemplate> createOrchestratorTemplate({
    required String name,
    String description = '',
    String? sourceRunId,
    String? roomId,
    List<String> tags = const [],
    Json? planSkeleton,
  }) =>
      _createOrchestratorTemplate(
        name: name,
        description: description,
        sourceRunId: sourceRunId,
        roomId: roomId,
        tags: tags,
        planSkeleton: planSkeleton,
      );

  @override
  Future<OrchestratorTemplate> updateOrchestratorTemplate(
    String templateId,
    Json patch, {
    required String etag,
  }) =>
      _updateOrchestratorTemplate(templateId, patch, etag: etag);

  @override
  Future<void> deleteOrchestratorTemplate(String templateId, {required String etag}) =>
      _deleteOrchestratorTemplate(templateId, etag: etag);

  @override
  Future<MinuteEntry> appendUserMinute(
    String roomId, {
    required String title,
    required List<String> bullets,
    MinuteKind kind = MinuteKind.decision,
    bool triggerScribe = true,
  }) async {
    await _sleep(50);
    final now = DateTime.now();
    final mid = newId('ms');
    final pid = _projectByRoom[roomId] ?? '';
    final git = _gitByProject[pid] ?? const GitState();
    final entry = _pushMinute(
      roomId: roomId,
      milestoneId: mid,
      alignedAt: now,
      track: MinuteTrack.user,
      kind: kind,
      authorId: userId,
      title: title,
      bullets: bullets,
      gitRef: git.lastCommit.isEmpty ? null : git.lastCommit,
    );
    if (triggerScribe) {
      unawaited(_runScribeAlignment(
        roomId: roomId,
        milestoneId: mid,
        alignedAt: now,
        kind: kind,
        title: '已记录用户拍板：$title',
        bullets: [
          '人工结论核对：${bullets.first}',
          '已广播至当前圆桌跟踪面板，后续唤醒成员将自动读取本条决策',
        ],
        gitRef: git.lastCommit.isEmpty ? null : git.lastCommit,
      ));
    }
    return entry;
  }

  @override
  Future<GitState> setGitWriteLock(String projectId, String? memberId) async {
    await _sleep(50);
    final current = _gitByProject[projectId] ?? const GitState();
    // 0.6+ projects.sharedWrites：并行可写，兼容旧接口直接返回。
    final next = current.copyWith(writeLockMemberId: null, updatedAt: DateTime.now());
    _gitByProject[projectId] = next;
    _emit(ProjectGitChanged(projectId: projectId, git: next));
    for (final entry in _boards.entries.toList()) {
      if (entry.value.projectId == projectId) {
        final updated = entry.value.copyWith(git: next);
        _boards[entry.key] = updated;
        _emit(BoardChanged(updated));
      }
    }
    return next;
  }

  // -------------------------------------------------------------------------
  // 发言与调度
  // -------------------------------------------------------------------------

  @override
  Future<SendReceipt> sendMessage(SendMessageRequest r) async {
    await _sleep(60);
    final signature = jsonEncode([r.roomId, r.toJson()]);
    final previous = _sendReceipts[r.clientMessageId];
    if (previous != null) {
      if (previous.signature != signature) {
        throw const BackendException('同一消息编号已用于不同请求', status: 409, code: 'conflict');
      }
      final run = previous.receipt.run;
      return SendReceipt(
        id: r.clientMessageId,
        message: await getMessage(r.roomId, r.clientMessageId),
        run: run == null ? null : _orch._requireRun(r.roomId, run.id).toSummary(),
      );
    }
    if (r.mode == SendMode.orchestrate) {
      final existingRunId = r.orchestrate?['runId'] as String?;
      if (existingRunId != null && existingRunId.isNotEmpty) {
        if (!_orch._requireRun(r.roomId, existingRunId).state.isLive) {
          throw const BackendException('运行已结束', status: 409, code: 'invalid_run_state');
        }
      } else {
        final limit = (_collab.hostSettings.orchestrator?.maxActiveRunsPerRoom ?? 1).clamp(1, 3);
        final active = (_orch.runsByRoom[r.roomId] ?? const <OrchestratorRun>[])
            .where((run) => run.state.isLive)
            .toList();
        if (active.length >= limit) {
          throw BackendException(
            '当前圆桌已有进行中的指挥运行（上限 $limit）。请先结束当前 Run，或在主机设置里调高并发上限。',
            status: 409,
            code: 'run_limit',
            details: {
              'limit': limit,
              'activeRuns': [
                for (final a in active) {'id': a.id, 'title': a.title, 'state': a.state.wire},
              ],
            },
          );
        }
      }
    }
    final wakes = r.mode != SendMode.group;
    final firstTargets = r.firstWake;
    final userMsg = Message(
      id: r.clientMessageId,
      roomId: r.roomId,
      authorId: userId,
      to: r.recipients,
      replyToId: r.replyToId,
      createdAt: DateTime.now(),
      body: r.body,
      deliveries: {
        if (wakes)
          for (final m in firstTargets) m: DeliveryState.queued,
      },
      deliveryRecords: {
        if (wakes)
          for (final m in firstTargets) m: const DeliveryRecord(state: 'queued'),
      },
      attachmentIds: r.attachmentIds,
      meta: {
        'mode': r.mode.name,
        if (r.mode.isChatMode && !r.allowMemberCalls) 'allowMemberCalls': false,
      },
    );
    _addMessage(userMsg);
    _touchRoom(r.roomId, '你：${_firstLine(r.body)}');

    RunSummary? summary;
    switch (r.mode) {
      case SendMode.orchestrate:
        final run = _orch.compileFromMessage(r.roomId, userMsg.id, r.body, r.orchestrate);
        if (r.orchestrate?['runId'] != null) {
          summary = run.toSummary();
          break;
        }
        final cardMsg = Message(
          id: newId('m-orch'),
          roomId: r.roomId,
          authorId: orchestratorId,
          replyToId: userMsg.id,
          createdAt: DateTime.now(),
          body: run.state == RunState.draft
              ? '已为你编译工作安排「${run.title}」（${run.plan?.tasks.length ?? 0} 个任务）。请在安排卡中确认后点击「开始」，或直接回复要调整的分工。'
              : '已按安排「${run.title}」直接开工（第 ${run.iteration}/${run.maxIterations} 轮），正在派发就绪任务。',
          meta: {'runId': run.id, 'orchestratorCard': true},
        );
        _addMessage(cardMsg);
        final withCard = run.copyWith(planCardMessageId: cardMsg.id);
        _orch._saveRun(withCard);
        summary = withCard.toSummary();
      case SendMode.group:
        break;
      case SendMode.direct:
      case SendMode.fanout:
        final call = r.allowMemberCalls ? _demoCall(r, _name, _rooms[r.roomId]?.memberIds ?? const []) : null;
        for (var i = 0; i < r.recipients.length; i++) {
          final turn = _Turn(
            roomId: r.roomId,
            memberId: r.recipients[i],
            triggerId: userMsg.id,
            prompt: r.body,
            call: call != null && call.$1 == r.recipients[i] ? call.$2 : null,
          );
          unawaited(_delayedTurn(Duration(milliseconds: 180 + i * 520), turn));
        }
      case SendMode.discuss:
        unawaited(r.discussion != null ? _runDebate(r, userMsg) : _runDiscussion(r, userMsg));
      case SendMode.relay:
        unawaited(_runRelay(r, userMsg));
      case SendMode.board:
        final rawItems = (r.board?['items'] as List? ?? const []).whereType<Map>().toList();
        for (var i = 0; i < rawItems.length; i++) {
          final item = rawItems[i].cast<String, Object?>();
          final assignee = r.recipients.isEmpty ? null : r.recipients[i % r.recipients.length];
          unawaited(upsertBoardItem(
            r.roomId,
            id: item['id'] as String?,
            title: (item['title'] as String?) ?? '协作工作项 #${i + 1}',
            status: i == 0 ? BoardItemStatus.doing : BoardItemStatus.todo,
            ownerId: assignee,
            dependsOn: (item['dependsOn'] as List? ?? const []).map((e) => '$e').toList(),
            paths: (item['paths'] as List? ?? const []).map((e) => '$e').toList(),
            acceptance: AcceptanceSpec.fromWire(item['acceptance']),
          ));
        }
        if (r.recipients.isNotEmpty) {
          final turn = _Turn(roomId: r.roomId, memberId: r.recipients.first, triggerId: userMsg.id, prompt: r.body);
          unawaited(_delayedTurn(const Duration(milliseconds: 240), turn));
        }
    }
    final receipt = SendReceipt(id: userMsg.id, message: userMsg, run: summary);
    _sendReceipts[userMsg.id] = (signature: signature, receipt: receipt);
    return receipt;
  }

  @override
  Future<void> relayControl(String roomId, RelayCommand command) async {
    final task = _tasks[roomId];
    final run = _relays[roomId];
    switch (command) {
      case RelayCommand.pause:
        if (run == null || task == null) return;
        run.paused = true;
        _setTask(task.copyWith(status: RelayStatus.paused));
        _addEvent(roomId, '已暂停后续投递 · 当前一轮结束后停下', const {'type': 'relay.pause'});
      case RelayCommand.resume:
        if (run == null || task == null) return;
        run.paused = false;
        run.release();
        _setTask(task.copyWith(status: RelayStatus.running));
        _addEvent(roomId, '继续进行', const {'type': 'relay.resume'});
      case RelayCommand.stop:
        if (task == null) return;
        if (run != null) {
          run.stopped = true;
          run.release();
        } else {
          final finished = task.status == RelayStatus.awaitingUser;
          _setTask(task.copyWith(status: finished ? RelayStatus.finished : RelayStatus.stopped, holderId: null));
          _addEvent(roomId, finished ? '你结束了这次会议议题' : '已停止', const {'type': 'relay.stop'});
        }
      case RelayCommand.retry:
        if (task == null || task.status != RelayStatus.awaitingUser) return;
        _setTask(task.copyWith(status: RelayStatus.running));
        _addEvent(roomId, '从中断的阶段重新开始', const {'type': 'relay.resume'});
    }
  }

  @override
  Future<ProcessPanel> processPanel(String roomId, String turnKey) async {
    await _sleep(20);
    final srcId = _process.sourceIdOf(turnKey);
    final src = srcId == null ? null : _find(roomId, srcId);
    final brief = src == null
        ? null
        : SourceMessageBrief(id: src.id, authorId: src.authorId, body: src.body, createdAt: src.createdAt);
    return _process.panel(roomId, turnKey, sourceMessage: brief);
  }

  @override
  Future<ProcessStepPage> processSteps(
    String roomId,
    String turnKey, {
    String? group,
    int offset = 0,
    int limit = 200,
    String? fileFormat,
  }) async {
    await _sleep(20);
    return _process.steps(turnKey, group: group, offset: offset, limit: limit, fileFormat: fileFormat);
  }

  @override
  Future<ProcessDetail> processDetail(
    String roomId,
    String turnKey,
    String stepId, {
    int offset = 0,
    int limit = 4096,
    int? generation,
    int? tail,
  }) async {
    await _sleep(20);
    final detail = _process.detail(turnKey, stepId, offset: offset, limit: limit, generation: generation, tail: tail);
    if (detail == null) throw const BackendException('没有这个过程步骤', status: 404);
    return detail;
  }

  @override
  Future<TurnFilesPage> processFiles(String roomId, String turnKey, {int offset = 0, int limit = 50}) async {
    await _sleep(20);
    return _process.filesOfTurn(turnKey, offset: offset, limit: limit);
  }

  @override
  Future<TurnFilePatchPage> processFilePatch(
    String roomId,
    String turnKey,
    String fileId, {
    int offset = 0,
    int limit = 4096,
    int? version,
  }) async {
    await _sleep(20);
    final page = _process.filePatch(turnKey, fileId, offset: offset, limit: limit, version: version);
    if (page == null) throw const BackendException('没有这个文件记录', status: 404);
    return page;
  }

  @override
  Future<RoundFlowGraph> roundFlow(String roomId, String roundId, {int limit = 100, String? after}) async {
    await _sleep(20);
    final list = _messages[roomId] ?? const <Message>[];
    final nodes = <RoundFlowNode>[];
    final edges = <RoundFlowEdge>[];
    final included = <String>{};
    for (final m in list) {
      if (m.id == roundId || m.roundId == roundId || (m.replyToId != null && included.contains(m.replyToId))) {
        if (!m.isEvent) {
          included.add(m.id);
          nodes.add(RoundFlowNode(
            id: m.id,
            kind: m.isUser ? 'root' : 'turn',
            messageId: m.id,
            authorId: m.authorId,
            state: m.state.name,
            processRef: m.processRef,
          ));
          if (m.replyToId != null && included.contains(m.replyToId)) {
            edges.add(RoundFlowEdge(
              id: 'edge_${m.replyToId}_${m.id}',
              kind: m.replyToId == roundId ? 'dispatch' : 'handoff',
              source: m.replyToId!,
              target: m.id,
            ));
          }
        }
      }
    }
    return RoundFlowGraph(roundId: roundId, nodes: nodes, edges: edges);
  }

  @override
  Future<ProcessView> setProcessView(String roomId, String turnKey, Json patch) async => _process.patchView(turnKey, patch);

  // -------------------------------------------------------------------------
  // Tab 输入补全（演示模式模拟）
  // -------------------------------------------------------------------------

  @override
  Future<AutocompleteCatalog> autocompleteCatalog() async {
    await _sleep(25);
    return _autocomplete.catalog();
  }

  @override
  Future<AutocompleteSettings> autocompleteSettings() async {
    await _sleep(25);
    return _autocomplete.settings();
  }

  @override
  Future<AutocompleteSettings> updateAutocompleteSettings(Json patch, {String? ifMatch}) async {
    await _sleep(40);
    try {
      final updated = _autocomplete.updateSettings(patch, ifMatch: ifMatch);
      _emit(AutocompleteSettingsChanged(updated));
      return updated;
    } on StateError {
      throw const BackendException('补全配置已被其他设备修改，请刷新后再保存', status: 412, code: 'revision_conflict');
    }
  }

  @override
  Future<AutocompleteModelsResult> autocompleteModels({Json? override}) async {
    await _sleep(120);
    return _autocomplete.listModels(override: override);
  }

  @override
  Future<AutocompleteTestResult> autocompleteTest({Json? override}) async {
    await _sleep(140);
    return _autocomplete.testConnection(override: override);
  }

  @override
  Future<AutocompletePredictResult> predictAutocomplete(AutocompletePredictRequest request) async {
    await _sleep(85);
    final rid = request.roomId;
    final paths = [
      for (final a in (_artifacts[rid] ?? const <Artifact>[]))
        if (a.path != null && a.path!.isNotEmpty) a.path!,
    ];
    final goal = rid == null ? '' : (_boards[rid]?.goal ?? '');
    return _autocomplete.predict(request, artifactPaths: paths, roomGoal: goal);
  }

  @override
  Future<AutocompleteStats> autocompleteStats() async {
    await _sleep(20);
    return _autocomplete.stats();
  }

  @override
  Future<AutocompleteStats> recordAutocompleteEvent(String event, {int chars = 0, String? roomId}) async =>
      _autocomplete.recordEvent(event, chars: chars);

  @override
  Future<AutocompleteStats> resetAutocompleteStats() async {
    await _sleep(30);
    return _autocomplete.resetStats();
  }

  @override
  Future<void> cancelTurn(String memberId, {String? roomId, String? turnKey}) async {
    _cancel[memberId] = true;
    for (final entry in _approvals.entries) {
      if (roomId != null && entry.key != roomId) continue;
      for (final a in entry.value) {
        if (a.memberId == memberId && a.isPending) {
          if (a.id == 'ap-sol-pytest' && (turnKey == null || turnKey == 'm5')) {
            // 种子待审批回合直接停止为 cancelled
            final list = entry.value;
            final idx = list.indexWhere((x) => x.id == a.id);
            if (idx >= 0) list[idx] = a.resolve('reject_once');
            _emit(ApprovalResolved(roomId: a.roomId, approvalId: a.id, optionId: 'reject_once'));
            _process.step('m5', group: 'approvals', kind: 'approval', source: a.id, title: '审批已取消', status: StepStatus.cancelled);
            _process.finish('m5', 'cancelled');
            _patch(
              a.roomId,
              'm5',
              state: MessageState.cancelled,
              processRef: ProcessRef(turnKey: 'm5', summary: _process.summaryOf('m5')),
            );
            _setMember(memberId, (m) => m.copyWith(status: MemberStatus.idle, activity: null));
            _addEvent(a.roomId, '你停止了 ${_name(memberId)} 的这一轮任务', const {'type': 'turn.cancel'});
            return;
          }
          await resolveApproval(a.id, 'reject_once');
        }
      }
    }
    if (roomId != null && turnKey != null && _process.has(turnKey)) {
      _process.finish(turnKey, 'cancelled');
      _patch(
        roomId,
        turnKey,
        state: MessageState.cancelled,
        processRef: ProcessRef(turnKey: turnKey, summary: _process.summaryOf(turnKey)),
      );
      _setMember(memberId, (m) => m.copyWith(status: MemberStatus.idle, activity: null));
    }
  }

  @override
  Future<MessageRemoval> removeMessage(String roomId, String messageId, {required bool recall}) async {
    final msg = _find(roomId, messageId);
    if (msg == null || !(recall ? msg.canRecall : msg.canDelete)) {
      throw const BackendException('消息状态已变化，请刷新后重试', status: 409);
    }
    final queued = [for (final e in msg.deliveries.entries) if (e.value == DeliveryState.queued) e.key];
    for (final id in queued) {
      _patchDelivery(roomId, messageId, id, DeliveryState.cancelled);
    }
    final removed = <String>[];
    if (!recall || queued.length == msg.deliveries.length) {
      removed.add(messageId);
      if (msg.processRef case final ref?) {
        removed.addAll(_messages[roomId]!.where((m) => m.meta['producerTurnKey'] == ref.turnKey).map((m) => m.id));
      }
      _messages[roomId]!.removeWhere((m) => removed.contains(m.id));
      for (final id in removed) {
        _emit(MessagePatched(roomId: roomId, messageId: id, meta: {'removed': recall ? 'recalled' : 'deleted'}));
      }
      _touchRoom(roomId, _messages[roomId]!.lastOrNull?.body ?? '');
    }
    return MessageRemoval(removedIds: removed, cancelled: queued);
  }

  @override
  Future<void> stopRoom(String roomId) async {
    _roomStops.update(roomId, (generation) => generation + 1, ifAbsent: () => 1);
    await relayControl(roomId, RelayCommand.stop);
    for (final run in List.of(_orch.runsByRoom[roomId] ?? const <OrchestratorRun>[])) {
      if (run.state.isLive) await stopRun(roomId, run.id, etag: run.etag);
    }
    final seatsWaitingForApproval = {
      for (final a in _approvals[roomId] ?? const <ApprovalRequest>[])
        if (a.isPending) a.memberId,
    };
    for (final member in seatsWaitingForApproval) {
      await cancelTurn(member, roomId: roomId);
    }
  }

  @override
  Future<int?> roomTokens(String roomId) async => _process.roomTokens(roomId);

  String _mockFileBody(String path) {
    final norm = path.replaceAll('\\', '/');
    if (norm.endsWith('retry.py') && !norm.endsWith('test_retry.py')) {
      return 'import asyncio\nimport uuid\n\nfrom .ledger import WriteLedger\n\n\n'
          'class RetryExhausted(RuntimeError):\n    pass\n\n\n'
          'async def send_with_retry(client, payload, ledger: WriteLedger, attempts=5):\n'
          '    request_id = payload.setdefault("request_id", str(uuid.uuid4()))\n'
          '    await ledger.record_pending(request_id, payload)\n'
          '    for i in range(attempts):\n'
          '        try:\n'
          '            ack = await client.send(payload)\n'
          '            await ledger.record_result(request_id, ack)\n'
          '            return ack\n'
          '        except (TimeoutError, ConnectionError) as exc:\n'
          '            existing = await client.lookup(request_id)\n'
          '            if existing is not None:\n'
          '                await ledger.record_result(request_id, existing)\n'
          '                return existing\n'
          '            ledger.note_failure(request_id, exc)\n'
          '            await asyncio.sleep(min(2 ** i, 30))\n'
          '    raise RetryExhausted(request_id)\n';
    }
    if (norm.endsWith('ledger.py') && !norm.endsWith('test_ledger.py')) {
      return 'import json\nimport sqlite3\n\n\n'
          'class WriteLedger:\n'
          '    def __init__(self, path: str = ":memory:"):\n'
          '        self.db = sqlite3.connect(path)\n'
          '        self.db.execute("CREATE TABLE IF NOT EXISTS writes(id TEXT PRIMARY KEY, state TEXT, ack TEXT)")\n\n'
          '    async def record_pending(self, request_id: str, payload: dict):\n'
          '        self.db.execute("INSERT OR IGNORE INTO writes VALUES(?, ?, ?)", (request_id, "pending", json.dumps(payload)))\n'
          '        self.db.commit()\n\n'
          '    async def record_result(self, request_id: str, ack: dict):\n'
          '        self.db.execute("UPDATE writes SET state=?, ack=? WHERE id=?", ("done", json.dumps(ack), request_id))\n'
          '        self.db.commit()\n';
    }
    if (norm.endsWith('test_retry.py')) {
      return 'import pytest\n\nfrom sync.retry import send_with_retry\n\n\n'
          '@pytest.mark.asyncio\n'
          'async def test_disconnect_before_write(flaky_client, memory_ledger):\n'
          '    flaky_client.fail_once_before_write()\n'
          '    ack = await send_with_retry(flaky_client, {"op": "put", "key": "a"}, memory_ledger)\n'
          '    assert ack["ok"] is True\n'
          '    assert flaky_client.server_writes == 1\n\n\n'
          '@pytest.mark.asyncio\n'
          'async def test_ack_lost_after_write(flaky_client, memory_ledger):\n'
          '    flaky_client.drop_first_ack()\n'
          '    ack = await send_with_retry(flaky_client, {"op": "put", "key": "b"}, memory_ledger)\n'
          '    assert ack["ok"] is True\n'
          '    assert flaky_client.server_writes == 1\n'
          '    assert flaky_client.lookups == 1\n';
    }
    if (norm == 'README.md') {
      return '# file-sync\n\n'
          '断网也不丢写入的文件同步工具。客户端把每次写入登记进本地台账（`WriteLedger`），'
          '重连后先按请求编号查询服务端，再决定是否重发。\n\n'
          '## 快速开始\n\n'
          '```bash\npip install -e .\npython -m sync.cli push ./notes --server https://sync.example.com\n```\n\n'
          '## 目录\n\n'
          '| 路径 | 说明 |\n| --- | --- |\n'
          '| `src/sync/retry.py` | 指数退避重试与请求编号 |\n'
          '| `src/sync/ledger.py` | 写入台账（SQLite） |\n'
          '| `tests/test_retry.py` | 断网前、回执丢失两种场景 |\n'
          '| `docs/retry-policy.md` | 退避策略与上限 |\n\n'
          '## 设计要点\n\n'
          '- 每次写入先生成 `request_id` 并登记为 pending。\n'
          '- 超时后不盲目重发：先 `lookup(request_id)`，服务端已写入就直接补记结果。\n'
          '- 最多重试 5 次，单次等待上限 30 秒，见 [退避策略](docs/retry-policy.md)。\n';
    }
    if (norm.endsWith('retry-policy.md')) {
      return '# 退避策略\n\n'
          '采用 decorrelated jitter：初始 0.5 秒，每次在 `[base, prev * 3]` 之间随机，上限 30 秒。\n\n'
          '1. 连接错误与超时会重试；4xx 不重试。\n'
          '2. 服务端返回 `429` 时按 `Retry-After` 等待。\n'
          '3. 连续 5 次失败抛出 `RetryExhausted`，由上层决定是否排队。\n\n'
          '> 实现位置：`src/sync/retry.py:11`，测试：`tests/test_retry.py`。\n';
    }
    if (norm.endsWith('pyproject.toml')) {
      return '[project]\nname = "file-sync"\nversion = "0.4.0"\nrequires-python = ">=3.11"\n'
          'dependencies = ["httpx>=0.27", "websockets>=12"]\n\n'
          '[project.optional-dependencies]\ntest = ["pytest>=8", "pytest-asyncio>=0.23"]\n\n'
          '[tool.pytest.ini_options]\nasyncio_mode = "auto"\ntestpaths = ["tests"]\n';
    }
    if (norm.endsWith('conftest.py')) {
      return 'import pytest\n\nfrom tests.fixtures.flaky_server import FlakyClient\nfrom sync.ledger import WriteLedger\n\n\n'
          '@pytest.fixture\ndef flaky_client():\n    return FlakyClient()\n\n\n'
          '@pytest.fixture\ndef memory_ledger(tmp_path):\n    ledger = WriteLedger(tmp_path / "ledger.sqlite3")\n'
          '    yield ledger\n    ledger.close()\n';
    }
    if (norm.endsWith('simulate_drop_ack.py')) {
      return '"""Run N rounds with the first ack dropped and count duplicate writes."""\n'
          'import argparse\nimport asyncio\n\nfrom sync.retry import send_with_retry\n'
          'from tests.fixtures.flaky_server import FlakyClient\n\n\n'
          'async def main(rounds: int) -> None:\n    duplicates = 0\n    for _ in range(rounds):\n'
          '        client = FlakyClient()\n        client.drop_first_ack()\n'
          '        await send_with_retry(client, {"op": "put"}, client.ledger)\n'
          '        duplicates += client.server_writes > 1\n'
          '    print(f"{duplicates}/{rounds} rounds wrote twice")\n\n\n'
          'if __name__ == "__main__":\n    parser = argparse.ArgumentParser()\n'
          '    parser.add_argument("--rounds", type=int, default=50)\n'
          '    asyncio.run(main(parser.parse_args().rounds))\n';
    }
    if (norm.endsWith('.csv')) {
      return 'round,dropped_ack,duplicates,latency_ms\n1,yes,0,812\n2,no,0,95\n3,yes,0,1204\n4,yes,0,766\n5,no,0,88\n';
    }
    return '# 演示项目文件：$norm\n# 当前处于本地演示模式，连接真实 AgentsHost 后将直接读取项目磁盘原文。\n';
  }

  @override
  Future<FilePreviewData> previewProjectFile(String projectId, String path, {int page = 0, int offset = 0, int limit = 40, int? line}) async {
    await _sleep(40);
    final body = _mockFileBody(path);
    final name = path.split(RegExp(r'[\\/]')).last;
    return _textPreview(name, body, offset, line);
  }

  FilePreviewData _textPreview(String name, String body, int offset, int? line, {String mime = 'text/plain', String? kind}) {
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : 'txt';
    final points = body.runes.toList();
    var start = offset.clamp(0, points.length);
    var firstLine = 1 + points.take(start).where((p) => p == 10).length;
    if (start == 0 && line != null) {
      while (firstLine < line) {
        final next = points.indexOf(10, start);
        if (next < 0) break;
        start = next + 1;
        firstLine++;
      }
    }
    final end = min(start + 65536, points.length);
    return FilePreviewData(
      name: name, mime: mime,
      kind: kind ?? switch (ext) {
        'md' || 'markdown' => 'markdown',
        'diff' || 'patch' => 'diff',
        'txt' || 'log' || 'csv' || 'tsv' => 'text',
        _ => 'code',
      },
      size: utf8.encode(body).length, etag: '"mock-${body.hashCode}"',
      text: String.fromCharCodes(points, start, end), encoding: 'utf-8', language: ext,
      startLine: firstLine, offset: start, nextOffset: end < points.length ? end : null,
    );
  }

  @override
  Future<FilePreviewData> previewArtifact(String roomId, String artifactId, {int page = 0, int offset = 0, int limit = 40, int? line}) async {
    await _sleep(40);
    final a = _artifacts[roomId]?.where((x) => x.id == artifactId).firstOrNull;
    if (a == null) throw const BackendException('该圆桌没有此产物', status: 404);
    if (a.path != null && a.path!.isNotEmpty) {
      final pid = _projectByRoom[roomId] ?? 'p-sync';
      return previewProjectFile(pid, a.path!, page: page, offset: offset, limit: limit, line: line);
    }
    final text = a.diff ?? a.summary ?? '';
    return _textPreview(a.title, text, offset, line, kind: a.diff != null ? 'diff' : 'text');
  }

  @override
  Future<Uint8List> renderProjectFile(String projectId, String path, {int page = 0, int edge = 1024}) async =>
      throw const BackendException('演示模式此文件不是图片/PDF', status: 415);

  @override
  Future<Uint8List> renderArtifact(String roomId, String artifactId, {int page = 0, int edge = 1024}) async =>
      throw const BackendException('演示模式此产物不是图片/PDF', status: 415);

  @override
  Future<(Uint8List bytes, String filename)> downloadProjectFile(String projectId, String path) async {
    await _sleep(40);
    final body = _mockFileBody(path);
    return (Uint8List.fromList(utf8.encode(body)), path.split(RegExp(r'[\\/]')).last);
  }

  @override
  Future<(Uint8List bytes, String filename)> downloadArtifact(String roomId, String artifactId) async {
    await _sleep(40);
    final a = _artifacts[roomId]?.where((x) => x.id == artifactId).firstOrNull;
    if (a == null) throw const BackendException('该圆桌没有此产物', status: 404);
    if (a.path != null && a.path!.isNotEmpty) {
      return downloadProjectFile(_projectByRoom[roomId] ?? 'p-sync', a.path!);
    }
    final text = a.diff ?? a.summary ?? '';
    return (Uint8List.fromList(utf8.encode(text)), '${a.id}.diff');
  }

  @override
  Future<String> revealProjectFile(String projectId, String path) async {
    await _sleep(30);
    final root = _projects.where((p) => p.id == projectId).firstOrNull?.path ?? r'D:\work\file-sync';
    return '$root\\${path.replaceAll('/', '\\')}';
  }

  @override
  Future<String> revealArtifact(String roomId, String artifactId) async {
    final a = _artifacts[roomId]?.where((x) => x.id == artifactId).firstOrNull;
    if (a == null || a.path == null) throw const BackendException('此产物没有对应的本地项目文件', status: 409, code: 'no_local_file');
    return revealProjectFile(_projectByRoom[roomId] ?? 'p-sync', a.path!);
  }

  @override
  Future<void> resolveApproval(String approvalId, String optionId, {List<String>? prefix}) async {
    for (final entry in _approvals.entries) {
      final list = entry.value;
      final i = list.indexWhere((a) => a.id == approvalId);
      if (i < 0) continue;
      final a = list[i];
      if (!a.isPending) return;
      list[i] = a.resolve(optionId);
      final option = a.options.firstWhere((o) => o.id == optionId, orElse: () => a.options.last);
      if (option.kind == PermissionKind.allowAlways || option.kind == PermissionKind.allowSession) {
        _alwaysAllow.add(a.memberId);
      }
      if (option.kind == PermissionKind.allowPrefix) {
        final effectivePrefix = (prefix != null && prefix.isNotEmpty)
            ? prefix
            : (option.prefix ?? a.suggestedRule?.prefix ?? a.detail.trim().split(RegExp(r'\s+')).take(2).toList());
        if (effectivePrefix.isNotEmpty) {
          final key = '${a.roomId}/${a.memberId}';
          final cur = _approvalRules[key] ??
              ApprovalRulesDoc(roomId: a.roomId, memberId: a.memberId, revision: 1, etag: '"rules-1"', guards: _defaultGuards);
          final nextRev = cur.revision + 1;
          final nextDoc = ApprovalRulesDoc(
            roomId: a.roomId,
            memberId: a.memberId,
            revision: nextRev,
            etag: '"rules-$nextRev"',
            rules: [
              ...cur.rules,
              ApprovalRule(
                id: newId('rule'),
                match: 'commandPrefix',
                decision: 'allow',
                prefix: effectivePrefix,
              ),
            ],
            guards: _defaultGuards,
          );
          _approvalRules[key] = nextDoc;
          _emit(ApprovalRulesUpdated(nextDoc));
        }
      }
      final link = _approvalSteps[a.id];
      if (link != null) {
        _process.step(link.$1,
            group: 'approvals',
            kind: 'approval',
            source: a.id,
            title: '审批结果',
            status: option.kind.isAllow ? StepStatus.done : StepStatus.rejected,
            attributes: {'decision': option.label});
      }
      _emit(ApprovalResolved(roomId: a.roomId, approvalId: a.id, optionId: optionId));
      final waiter = _approvalWaiters.remove(a.id);
      if (waiter != null && !waiter.isCompleted) {
        waiter.complete(optionId);
      } else if (a.id == 'ap-sol-pytest') {
        unawaited(_seedFollowUp(option.kind.isAllow));
      }
      return;
    }
  }

  @override
  Future<ApprovalRulesDoc> getApprovalRules(String roomId, String memberId) async {
    await _sleep(25);
    return _approvalRules['$roomId/$memberId'] ??
        ApprovalRulesDoc(roomId: roomId, memberId: memberId, revision: 1, etag: '"rules-1"', guards: _defaultGuards);
  }

  @override
  Future<ApprovalRulesDoc> putApprovalRules(
    String roomId,
    String memberId,
    List<ApprovalRule> rules, {
    required String etag,
  }) async {
    await _sleep(35);
    final key = '$roomId/$memberId';
    final cur = _approvalRules[key] ??
        ApprovalRulesDoc(roomId: roomId, memberId: memberId, revision: 1, etag: '"rules-1"', guards: _defaultGuards);
    if (etag.isNotEmpty && etag != cur.etag) {
      throw BackendException('审批规则已被修改，请刷新后再保存', status: 412, code: 'revision_conflict', details: {'etag': cur.etag});
    }
    final nextRev = cur.revision + 1;
    final next = ApprovalRulesDoc(
      roomId: roomId,
      memberId: memberId,
      revision: nextRev,
      etag: '"rules-$nextRev"',
      rules: [
        for (final r in rules)
          ApprovalRule(
            id: r.id.isEmpty ? newId('rule') : r.id,
            match: r.match,
            decision: r.decision,
            prefix: r.prefix,
            glob: r.glob,
          ),
      ],
      guards: _defaultGuards,
    );
    _approvalRules[key] = next;
    _emit(ApprovalRulesUpdated(next));
    return next;
  }

  @override
  Future<QuestionRequest> answerQuestion(String questionId, {Json? answers, bool cancel = false}) async {
    await _sleep(40);
    for (final entry in _questions.entries) {
      final list = entry.value;
      final i = list.indexWhere((q) => q.id == questionId);
      if (i < 0) continue;
      final q = list[i];
      if (!q.isPending) throw const BackendException('该提问已结束', status: 409, code: 'question_closed');
      final answered = QuestionRequest(
        id: q.id,
        roomId: q.roomId,
        memberId: q.memberId,
        turnKey: q.turnKey,
        stepId: q.stepId,
        method: q.method,
        questions: q.questions,
        isBlocking: q.isBlocking,
        autoResolutionMs: q.autoResolutionMs,
        state: cancel ? 'cancelled' : 'answered',
        answer: cancel ? null : (answers ?? const {}),
        createdAt: q.createdAt,
        answeredAt: DateTime.now(),
      );
      list[i] = answered;
      _emit(QuestionAnswered(answered));
      return answered;
    }
    throw const BackendException('提问不存在', status: 404, code: 'question_not_found');
  }

  // -------------------------------------------------------------------------
  // 圆桌互评（多选自由交流意见 + 双轨时间对齐纪要）
  // -------------------------------------------------------------------------

  Future<void> _runDiscussion(SendMessageRequest r, Message userMsg) async {
    final roomId = r.roomId;
    final members = r.recipients;
    final maxRounds = (r.handoffLimit ?? 4).clamp(2, 12);
    final run = _RelayRun();
    _relays[roomId] = run;
    final goal = _firstLine(r.body, max: 36);
    var task = TaskInfo(
      id: newId('task'),
      roomId: roomId,
      goal: '圆桌互评：$goal',
      ownerId: members.first,
      participantIds: members,
      handoffs: 0,
      handoffLimit: maxRounds,
      status: RelayStatus.running,
      holderId: members.first,
      criteria: [
        for (final m in members) Criterion('${_name(m)} 给出立场与互评意见'),
        Criterion((r.doneWhen?.trim().isNotEmpty ?? false) ? r.doneWhen!.trim() : '收敛共识并写入双轨纪要'),
      ],
      chain: [Handoff(from: userId, to: members.first, at: DateTime.now(), messageId: userMsg.id, note: '发起圆桌互评')],
    );
    _setTask(task);
    _addEvent(roomId, '圆桌互评开始 · ${members.map(_name).join(' ↔ ')} · 最多 $maxRounds 轮', const {'type': 'discuss.start'});

    final item = await _upsertMockBoardItem(
      roomId,
      title: '圆桌互评：$goal',
      status: BoardItemStatus.doing,
      ownerId: members.first,
      summary: '${members.map(_name).join('、')} 正在互相交换意见',
      updatedBy: userId,
    );

    var trigger = userMsg.id;
    final turns = min(maxRounds, max(members.length, 3));
    for (var i = 0; i < turns; i++) {
      final mid = members[i % members.length];
      final next = i + 1 < turns ? members[(i + 1) % members.length] : null;
      final msgId = await _enqueueTurn(_Turn(
        roomId: roomId,
        memberId: mid,
        triggerId: trigger,
        prompt: r.body,
        replyTo: next == null ? const [] : [next],
        next: next,
        discussionMode: true,
      ));
      if (run.stopped || msgId == null) break;

      final to = next ?? userId;
      final now = DateTime.now();
      final criteria = List.of(task.criteria);
      if (i < members.length) criteria[i] = Criterion(criteria[i].text, done: true);
      if (next == null) criteria[criteria.length - 1] = Criterion(criteria.last.text, done: true);
      task = task.copyWith(
        handoffs: task.handoffs + 1,
        holderId: to,
        criteria: criteria,
        status: next == null ? RelayStatus.awaitingUser : task.status,
        chain: [
          ...task.chain,
          Handoff(from: mid, to: to, at: now, messageId: msgId, note: next == null ? '互评收敛，等你拍板' : '交棒互评'),
        ],
      );
      _setTask(task);
      _addEvent(
        roomId,
        next == null
            ? '${_name(mid)} 完成互评收敛 · 轮次 ${task.handoffs}/$maxRounds'
            : '${_name(mid)} 邀请 ${_name(next)} 接力互评 · 轮次 ${task.handoffs}/$maxRounds',
        {'type': 'handoff', 'from': mid, 'to': to, 'n': task.handoffs, 'limit': maxRounds},
      );

      // 双轨并行时间对齐纪要：参会 AI 简报 + 轻量书记员对齐
      await _recordDualTrackHandoff(
        roomId: roomId,
        fromId: mid,
        toId: to,
        messageId: msgId,
        boardItemId: item.id,
        kind: next == null ? MinuteKind.decision : MinuteKind.handoff,
        title: next == null ? '${_name(mid)} 收敛圆桌意见并交回用户' : '${_name(mid)} → ${_name(next)} 互评交接',
        bullets: [
          '围绕「$goal」给出${_name(mid)}视角的补充与边界核查',
          next == null ? '各方观点已齐备，等待用户最终拍板' : '已通过 MCP 通知 ${_name(next)} 继续交叉复核',
        ],
      );

      await _upsertMockBoardItem(
        roomId,
        id: item.id,
        title: item.title,
        status: next == null ? BoardItemStatus.review : BoardItemStatus.doing,
        ownerId: next ?? mid,
        summary: next == null ? '互评已收敛，双轨纪要已对齐，最后一位的回复就是结果' : '第 ${task.handoffs} 轮：转交 ${_name(next)} 复核',
        updatedBy: mid,
      );

      if (run.paused) await run.waitResume();
      if (run.stopped) break;
      trigger = msgId;
    }
    if (run.stopped) {
      _setTask((_tasks[roomId] ?? task).copyWith(status: RelayStatus.stopped, holderId: null));
      _addEvent(roomId, '圆桌互评已停止', const {'type': 'relay.stop'});
    }
    _relays.remove(roomId);
  }

  // -------------------------------------------------------------------------
  // 圆桌讨论协议（立论 → 质询 → 答辩 → 裁决）：模拟宿主 debate.py 的阶段推进与 meta.debate 标记
  // -------------------------------------------------------------------------

  static const _debateStances = {
    'astra': ('先做最小可行方案：只落一条主路径，验证后再扩展', ['改动面小、回滚容易', '能最快拿到真实反馈'], '低估了后续扩展成本'),
    'carbon': ('先补齐异常路径（断网、并发、重复投递）再上线', ['线上问题大多出在异常路径', '事后返工成本更高'], '异常场景其实很少触发'),
    'sol': ('先定义可测的完成标准，再决定方案', ['没有检查项就没有共识的落点', '验收标准能反过来约束范围'], '标准本身也可能定错'),
  };

  (String, List<String>, String) _stanceOf(String member) =>
      _debateStances[member] ?? ('按职责先划清边界，再给出方案', ['职责清晰才能分工', '边界决定风险'], '边界划得过细');

  Future<void> _runDebate(SendMessageRequest r, Message userMsg) async {
    final roomId = r.roomId;
    final people = r.recipients;
    final opts = r.discussion!;
    final run = _RelayRun();
    _relays[roomId] = run;
    final roomMembers = _rooms[roomId]?.memberIds ?? people;
    final moderator = switch (opts.moderator) {
      DebateOptions.autoModerator => roomMembers.where((m) => !people.contains(m)).firstOrNull ?? people.first,
      final m => m,
    };
    final userDecides = moderator == DebateOptions.userModerator;
    final taskId = newId('task');
    final p = _firstLine(r.body, max: 24);
    final maxTurns = opts.budget(people.length);
    final criterion = (r.doneWhen?.trim().isNotEmpty ?? false) ? r.doneWhen!.trim() : '给出裁决：结论、共识、保留分歧与需要你决定的点';
    final positions = <String, Object?>{};
    final history = <Object?>[];
    final issues = <Json>[];
    final ready = <String, Object?>{};
    final debate = <String, Object?>{
      'depth': opts.depth.rounds,
      'moderator': moderator,
      'blind': opts.blind,
      'devilsAdvocate': opts.devilsAdvocate ? 'auto' : 'off',
      'phase': 'position',
      'round': 0,
      'phaseMembers': List.of(people),
      'advocate': null,
      'positions': positions,
      'history': history,
      'issues': issues,
      'ready': ready,
      'verdict': null,
      'maxTurns': maxTurns,
      'usedTurns': 0,
    };
    var used = 0;
    var criteriaDone = false;
    String? holder;

    void publish([RelayStatus? status]) {
      debate['usedTurns'] = used;
      final current = _tasks[roomId];
      _setTask(TaskInfo(
        id: taskId,
        roomId: roomId,
        goal: r.body,
        ownerId: userId,
        participantIds: people,
        handoffs: used,
        handoffLimit: maxTurns,
        status: status ?? (current?.id == taskId ? current!.status : RelayStatus.running),
        holderId: holder,
        criteria: [Criterion(criterion, done: criteriaDone)],
        mode: 'discuss',
        debate: DebateState.fromJson(debate),
      ));
    }

    void stamp(String msgId, Json info) {
      final m = _find(roomId, msgId);
      if (m == null) return;
      final meta = {...m.meta, 'debate': {'taskId': taskId, ...info}};
      final rev = m.revision + 1;
      final now = DateTime.now();
      _replace(roomId, m.copyWith(meta: meta, revision: rev, updatedAt: now));
      _emit(MessagePatched(roomId: roomId, messageId: msgId, meta: meta, revision: rev, updatedAt: now));
    }

    String phaseEvent(String phase, int round, List<String> members, String text) {
      final id = newId('e');
      _addMessage(Message(
        id: id,
        roomId: roomId,
        authorId: systemId,
        createdAt: DateTime.now(),
        kind: MessageKind.event,
        body: text,
        meta: {
          'type': 'debate.phase',
          'mode': 'discuss',
          'taskId': taskId,
          'phase': phase,
          'round': round,
          'members': members,
          'advocate': debate['advocate'],
          'moderator': moderator,
        },
      ));
      debate.addAll({'phase': phase, 'round': round, 'phaseMembers': List.of(members)});
      holder = members.length == 1 ? members.first : null;
      publish();
      return id;
    }

    /// 同一阶段的成员并行发言；返回 (成员, 回复 ID)。
    Future<List<(String, String)>> speak(String trigger, List<String> members, String Function(String m) body, {bool toUser = false}) async {
      final results = await Future.wait([
        for (var i = 0; i < members.length; i++)
          () async {
            await _sleep(i * 420);
            final id = await _enqueueTurn(_Turn(
              roomId: roomId,
              memberId: members[i],
              triggerId: trigger,
              prompt: r.body,
              replyTo: toUser ? const [userId] : [for (final o in people) if (o != members[i]) o],
              discussionMode: true,
              debateBody: body(members[i]),
            ));
            return (members[i], id);
          }(),
      ]);
      used += members.length;
      return [for (final (m, id) in results) if (id != null) (m, id)];
    }

    double confidenceOf(String m) => (positions[m] as Map?)?['confidence'] as double? ?? 0.6;

    void recordPosition(String m, String id, String phase, int round, String stance, double confidence, {bool? isReady}) {
      final (_, arguments, risk) = _stanceOf(m);
      positions[m] = {
        'stance': stance,
        'arguments': arguments,
        'assumptions': const ['团队规模和时间预算不变'],
        'confidence': confidence,
        'wouldChangeMind': '如果有数据表明$risk',
        'messageId': id,
        'round': round,
        'phase': phase,
      };
      history.add({'member': m, 'round': round, 'phase': phase, 'stance': stance, 'confidence': confidence, 'messageId': id});
      if (isReady != null) ready[m] = isReady;
    }

    _addEvent(
      roomId,
      '圆桌讨论开始：先各自${opts.blind ? '独立' : ''}立论，再交叉质询与答辩，直到分歧处理完或不再有新进展，'
      '${userDecides ? '由你裁决' : '由 ${_name(moderator)} 裁决'}',
      {
        'type': 'discuss.start',
        'mode': 'discuss',
        'taskId': taskId,
        'limit': maxTurns,
        'protocol': 'debate',
        'phase': 'position',
        'round': 0,
        'depth': opts.depth.rounds,
        'moderator': moderator,
        'blind': opts.blind,
      },
    );
    publish();
    final item = await _upsertMockBoardItem(
      roomId,
      title: '圆桌讨论：${_firstLine(r.body, max: 36)}',
      status: BoardItemStatus.doing,
      ownerId: people.first,
      summary: '${people.map(_name).join('、')} 独立立论中',
      updatedBy: userId,
    );

    // 立论：全体并行、各自独立。
    final initial = <String, double>{'astra': 0.72, 'carbon': 0.64, 'sol': 0.68};
    for (final (m, id) in await speak(userMsg.id, people, (m) {
      final (stance, arguments, risk) = _stanceOf(m);
      return '**立场**：关于「$p」，我主张$stance。\n\n'
          '**核心论据**\n${arguments.map((a) => '- $a').join('\n')}\n\n'
          '**我最可能错在**：$risk。\n\n置信度 ${(initial[m] ?? 0.6).toStringAsFixed(2)}。';
    })) {
      final (stance, _, _) = _stanceOf(m);
      recordPosition(m, id, 'position', 0, stance, initial[m] ?? 0.6, isReady: false);
      stamp(id, {'phase': 'position', 'round': 0, 'stance': stance, 'confidence': initial[m] ?? 0.6});
    }
    publish();

    var round = 0;
    while (!run.stopped) {
      if (run.paused) await run.waitResume();
      if (run.stopped) break;
      round++;
      // 上一轮被坚持 / 修正、这一轮没有继续追问的争点，视为接受答辩。
      for (final i in issues) {
        if (i['status'] == 'defended' || i['status'] == 'refined') i['status'] = 'resolved';
      }
      final advocate = opts.devilsAdvocate && people.length > 1 ? people[(round - 1) % people.length] : null;
      debate['advocate'] = advocate;
      final challengeEvent = phaseEvent(
        'challenge',
        round,
        people,
        '第 $round 轮 · 质询：每位成员先复述最强的对立观点，再指名反驳 1–3 个具体论点${advocate == null ? '' : '（反方：${_name(advocate)}）'}',
      );
      final targets = {for (var k = 0; k < people.length; k++) people[k]: people[(k + 1) % people.length]};
      final challenged = await speak(challengeEvent, people, (m) {
        final t = targets[m]!;
        final (theirs, _, _) = _stanceOf(t);
        return '先复述 ${_name(t)} 的最强版本：$theirs，这样做确实能控制风险。\n\n'
            '但我不同意其中一点：「$theirs」默认了时间预算足够。${m == advocate ? '（本轮我担任反方，专门论证相反方案。）' : ''}\n'
            '如果按这个顺序推进，最先暴露的问题会被推迟到上线之后。';
      });
      for (final (m, id) in challenged) {
        final t = targets[m]!;
        final (theirs, _, _) = _stanceOf(t);
        final severity = round == 1 && m == people.first ? 'blocking' : (round == 1 ? 'major' : 'minor');
        final issue = <String, Object?>{
          'id': 'iss_${issues.length + 1}',
          'raisedBy': m,
          'target': t,
          'claim': theirs,
          'objection': '默认时间预算足够；若按这个顺序推进，最先暴露的问题会被推迟到上线之后',
          'evidence': '',
          'severity': severity,
          'status': 'open',
          'round': round,
          'challengeMessageId': id,
          'messageIds': [id],
          'answer': null,
        };
        issues.add(issue);
        stamp(id, {
          'phase': 'challenge',
          'round': round,
          if (m == advocate) 'advocate': true,
          'challenges': [
            {'issueId': issue['id'], 'target': t, 'severity': severity, 'objection': issue['objection']},
          ],
        });
      }
      publish();
      if (run.paused) await run.waitResume();
      if (run.stopped) break;

      // 答辩：只有被质询的人发言，逐条让步 / 坚持 / 修正。
      final open = [for (final i in issues) if (i['status'] == 'open') i];
      final answering = [for (final m in people) if (open.any((i) => i['target'] == m)) m];
      if (answering.isNotEmpty) {
        final outcomeOf = <String, String>{
          for (var k = 0; k < answering.length; k++)
            answering[k]: round > 1 ? 'concede' : const ['concede', 'defend', 'refine'][k % 3],
        };
        final rebuttalEvent = phaseEvent(
          'rebuttal',
          round,
          answering,
          '第 $round 轮 · 答辩：${answering.map(_name).join('、')} 逐条回应 ${open.length} 条未决争点',
        );
        final answered = await speak(rebuttalEvent, answering, (m) {
          final mine = open.where((i) => i['target'] == m).toList();
          final outcome = outcomeOf[m]!;
          final verb = switch (outcome) { 'concede' => '让步', 'defend' => '坚持', _ => '修正' };
          return mine.map((i) => '**${i['id']} · $verb**：${switch (outcome) {
                'concede' => '对方说得对，时间预算确实是前提，我接受把验证前移。',
                'defend' => '我坚持原方案：实测上一版本只有 2% 的请求走到异常路径，推迟处理的代价可控。',
                _ => '我修正立场：保留主路径优先，但把最关键的一条异常路径一起纳入第一步。',
              }}').join('\n\n');
        });
        for (final (m, id) in answered) {
          final outcome = outcomeOf[m]!;
          final mine = open.where((i) => i['target'] == m).toList();
          for (final i in mine) {
            i['status'] = switch (outcome) { 'concede' => 'conceded', 'defend' => 'defended', _ => 'refined' };
            i['answer'] = {
              'outcome': outcome,
              'explanation': switch (outcome) {
                'concede' => '接受把验证前移',
                'defend' => '异常路径占比 2%，推迟处理的代价可控',
                _ => '主路径优先，同时纳入最关键的一条异常路径',
              },
              'evidence': outcome == 'defend' ? '上一版本请求日志' : '',
              'messageId': id,
              'round': round,
            };
            (i['messageIds'] as List).add(id);
          }
          final (stance, _, _) = _stanceOf(m);
          final shifted = outcome == 'defend' ? stance : '$stance（已吸收对方意见）';
          final conf = (confidenceOf(m) + (outcome == 'defend' ? 0.04 : -0.08)).clamp(0.3, 0.95).toDouble();
          recordPosition(m, id, 'rebuttal', round, shifted, double.parse(conf.toStringAsFixed(2)),
              isReady: outcome != 'defend' || round > 1);
          stamp(id, {
            'phase': 'rebuttal',
            'round': round,
            'stance': shifted,
            'confidence': double.parse(conf.toStringAsFixed(2)),
            'answers': [
              for (final i in mine)
                {'issueId': i['id'], 'outcome': outcome, 'challenger': i['raisedBy'], 'challengeMessageId': i['challengeMessageId']},
            ],
          });
        }
        for (final i in issues) {
          if (i['status'] == 'conceded') i['status'] = 'resolved';
        }
        publish();
      }
      for (final m in people) {
        if (!answering.contains(m) && round > 1) ready[m] = true;
      }
      final blocking = issues.any((i) => i['severity'] == 'blocking' && const ['open', 'defended', 'refined'].contains(i['status']));
      final allReady = people.every((m) => ready[m] == true);
      if (round >= opts.depth.rounds || (!blocking && allReady) || used + 2 * people.length + 1 > maxTurns) break;
    }

    if (run.stopped) {
      _setTask((_tasks[roomId] ?? TaskInfo(id: taskId, roomId: roomId, goal: r.body, ownerId: userId, participantIds: people, handoffs: used, handoffLimit: maxTurns, status: RelayStatus.stopped))
          .copyWith(status: RelayStatus.stopped, holderId: null));
      _addEvent(roomId, '讨论已停止', const {'type': 'relay.stop', 'mode': 'discuss'});
      _relays.remove(roomId);
      return;
    }

    // 裁决：主持人汇总；选择“我来裁决”时直接交给你。
    String? verdictBy;
    if (!userDecides) {
      final verdictEvent = phaseEvent('verdict', round, [moderator], '裁决：由 ${_name(moderator)} 主持，给出结论、保留分歧与需要你决定的点');
      final remaining = [for (final i in issues) if (const ['open', 'defended', 'refined'].contains(i['status'])) i];
      final verdicts = await speak(verdictEvent, [moderator], (_) {
        return '**裁决**：采用“主路径优先 + 最关键异常路径同步纳入”的折中方案。\n\n'
            '**理由**：质询中双方都承认时间预算是前提；实测数据支持推迟大部分异常处理，但阻塞争点要求至少覆盖一条关键路径。\n\n'
            '**共识**\n- 先定义可测的完成标准\n- 主路径优先落地\n\n'
            '${remaining.isEmpty ? '' : '**保留分歧**\n${remaining.map((i) => '- ${_name(i['target'] as String)}：${(i['answer'] as Map?)?['explanation'] ?? i['claim']}').join('\n')}\n\n'}'
            '**需要你决定**：第一步纳入哪条异常路径（断网重试 / 重复投递去重）。';
      }, toUser: true);
      for (final (m, id) in verdicts) {
        verdictBy = m;
        debate['verdict'] = {
          'recommendation': '采用“主路径优先 + 最关键异常路径同步纳入”的折中方案',
          'rationale': '双方都承认时间预算是前提；实测数据支持推迟大部分异常处理，但阻塞争点要求至少覆盖一条关键路径。',
          'consensus': const ['先定义可测的完成标准', '主路径优先落地'],
          'dissent': [
            for (final i in remaining) {'member': i['target'], 'argument': (i['answer'] as Map?)?['explanation'] ?? i['claim']},
          ],
          'openQuestions': const ['第一步纳入哪条异常路径（断网重试 / 重复投递去重）'],
          'confidence': 0.78,
          'needsUser': true,
          'messageId': id,
          'by': m,
        };
        stamp(id, {
          'phase': 'verdict',
          'round': round,
          'verdict': {'recommendation': '采用“主路径优先 + 最关键异常路径同步纳入”的折中方案', 'needsUser': true, 'confidence': 0.78},
        });
      }
    }
    final verdict = debate['verdict'] as Map?;
    final needsUser = verdict == null || verdict['needsUser'] == true;
    for (final i in issues) {
      if (const ['open', 'defended', 'refined'].contains(i['status']) && (needsUser || i['severity'] == 'blocking')) {
        i['status'] = 'escalated';
      }
    }
    final escalated = [for (final i in issues) if (i['status'] == 'escalated') i['id']];
    debate['phase'] = 'done';
    holder = userId;
    criteriaDone = verdict != null && !needsUser;
    publish(RelayStatus.awaitingUser);
    _addEvent(
      roomId,
      verdict != null && !needsUser
          ? '讨论结束：${_name(verdictBy ?? moderator)} 已给出结论'
          : '讨论结束：${escalated.isEmpty ? '有几点' : '有 ${escalated.length} 个分歧'}需要你拍板（直接在输入框回复你的决定即可）',
      {'type': 'debate.done', 'mode': 'discuss', 'taskId': taskId, 'needsUser': needsUser, 'escalated': escalated},
    );
    await _upsertMockBoardItem(
      roomId,
      id: item.id,
      title: item.title,
      status: BoardItemStatus.review,
      ownerId: userId,
      summary: needsUser ? '讨论结束，有几点需要你拍板' : '讨论结束，结论见主持人的裁决',
      updatedBy: verdictBy ?? moderator,
    );
    _relays.remove(roomId);
  }

  // -------------------------------------------------------------------------
  // 接力（同步更新跟踪面板 + 双轨时间对齐纪要）
  // -------------------------------------------------------------------------

  Future<void> _runRelay(SendMessageRequest r, Message userMsg) async {
    final roomId = r.roomId;
    final order = r.recipients;
    final limit = r.handoffLimit ?? 8;
    final run = _RelayRun();
    _relays[roomId] = run;
    final goal = _firstLine(r.body, max: 40);
    var task = TaskInfo(
      id: newId('task'),
      roomId: roomId,
      goal: goal,
      ownerId: order.first,
      participantIds: order,
      handoffs: 0,
      handoffLimit: limit,
      status: RelayStatus.running,
      holderId: order.first,
      criteria: [
        for (final m in order) Criterion('${_name(m)} 完成自己的一轮'),
        Criterion((r.doneWhen?.trim().isNotEmpty ?? false) ? r.doneWhen!.trim() : '结果回到你手里'),
      ],
      chain: [Handoff(from: userId, to: order.first, at: DateTime.now(), messageId: userMsg.id, note: '发起任务')],
    );
    _setTask(task);
    _addEvent(roomId, '接力开始 · 起点 ${_name(order.first)} · 交接上限 $limit', const {'type': 'relay.start'});

    final boardItem = await _upsertMockBoardItem(
      roomId,
      title: goal,
      status: BoardItemStatus.doing,
      ownerId: order.first,
      summary: '接力启动，当前由 ${_name(order.first)} 推进',
      updatedBy: userId,
    );
    var trigger = userMsg.id;
    for (var i = 0; i < order.length; i++) {
      final mid = order[i];
      final next = i + 1 < order.length ? order[i + 1] : null;
      final msgId = await _enqueueTurn(_Turn(
        roomId: roomId,
        memberId: mid,
        triggerId: trigger,
        prompt: r.body,
        replyTo: next == null ? const [] : [next],
        next: next,
      ));
      if (run.stopped || msgId == null) break;

      final to = next ?? userId;
      final criteria = List.of(task.criteria);
      criteria[i] = Criterion(criteria[i].text, done: true);
      if (next == null) criteria[criteria.length - 1] = Criterion(criteria.last.text, done: true);
      task = task.copyWith(
        handoffs: task.handoffs + 1,
        holderId: to,
        criteria: criteria,
        status: next == null ? RelayStatus.awaitingUser : task.status,
        chain: [
          ...task.chain,
          Handoff(from: mid, to: to, at: DateTime.now(), messageId: msgId, note: next == null ? '接力完成' : '继续处理'),
        ],
      );
      _setTask(task);
      final n = task.handoffs;
      _addEvent(
        roomId,
        next == null
            ? '接力完成：${_name(mid)} 的回复就是本轮结果'
            : '${_name(mid)} 把接力交给 ${_name(next)} · 交接 $n',
        {'type': 'handoff', 'from': mid, 'to': to, 'n': n, 'limit': limit},
      );

      await _recordDualTrackHandoff(
        roomId: roomId,
        fromId: mid,
        toId: to,
        messageId: msgId,
        boardItemId: boardItem.id,
        kind: MinuteKind.handoff,
        title: next == null ? '${_name(mid)} 完成交付并交回审阅' : '${_name(mid)} 交接给 ${_name(next)}（#$n）',
        bullets: [
          '已完成本轮处理并同步桌面卡片「$goal」',
          next == null ? '请用户审阅结果并决定是否合入主分支' : '已由 MCP minutes_append 移交 ${_name(next)}',
        ],
      );
      await _upsertMockBoardItem(
        roomId,
        id: boardItem.id,
        title: goal,
        status: next == null ? BoardItemStatus.review : BoardItemStatus.doing,
        ownerId: next ?? mid,
        summary: next == null ? '全部接力完成，最后一位的回复就是结果' : '已交接至 ${_name(next)}（第 $n 次）',
        updatedBy: mid,
      );

      if (next != null && n >= limit) {
        _setTask(task.copyWith(status: RelayStatus.awaitingUser, holderId: userId));
        _addEvent(roomId, '达到交接上限，任务回到你', const {'type': 'relay.limit'});
        break;
      }
      if (run.paused) await run.waitResume();
      if (run.stopped) break;
      trigger = msgId;
    }
    if (run.stopped) {
      _setTask((_tasks[roomId] ?? task).copyWith(status: RelayStatus.stopped, holderId: null));
      _addEvent(roomId, '接力已停止，未投递的消息已撤回', const {'type': 'relay.stop'});
    }
    _relays.remove(roomId);
  }

  // -------------------------------------------------------------------------
  // 双轨时间对齐纪要辅助（参会 AI 交接简报 + 轻量书记员并行对齐）
  // -------------------------------------------------------------------------

  Future<void> _recordDualTrackHandoff({
    required String roomId,
    required String fromId,
    required String toId,
    required String messageId,
    required String title,
    required List<String> bullets,
    MinuteKind kind = MinuteKind.handoff,
    String? boardItemId,
  }) async {
    final anchor = DateTime.now();
    final mid = newId('ms');
    final pid = _projectByRoom[roomId] ?? '';
    final git = _gitByProject[pid] ?? const GitState();
    final gitRef = git.lastCommit.isEmpty ? null : git.lastCommit;

    // 轨道 1：参会 AI 在交接时通过 MCP minutes_append 写入
    _pushMinute(
      roomId: roomId,
      milestoneId: mid,
      alignedAt: anchor,
      track: MinuteTrack.participant,
      kind: kind,
      authorId: fromId,
      title: title,
      bullets: bullets,
      refMessageIds: [messageId],
      boardItemId: boardItemId,
      gitRef: gitRef,
    );

    // 轨道 2：轻量书记员通过 handoff Hook 并行异步追加，保持完全一致的 milestoneId 与 alignedAt
    unawaited(_runScribeAlignment(
      roomId: roomId,
      milestoneId: mid,
      alignedAt: anchor,
      kind: kind,
      title: '对齐核验：${_name(fromId)} → ${_name(toId)}',
      bullets: [
        '核心节点：${bullets.first}',
        '共享 Git 实况：分支 ${git.branch}（改动 ${git.dirtyCount}），桌面状态已同步校验',
      ],
      refMessageIds: [messageId],
      boardItemId: boardItemId,
      gitRef: gitRef,
    ));
  }

  Future<void> _runScribeAlignment({
    required String roomId,
    required String milestoneId,
    required DateTime alignedAt,
    required MinuteKind kind,
    required String title,
    required List<String> bullets,
    List<String> refMessageIds = const [],
    String? boardItemId,
    String? gitRef,
  }) async {
    if (_closed) return;
    _scribe = _scribe.copyWith(status: ScribeStatus.summarizing);
    _emit(ScribeStatusChanged(_scribe));
    await _sleep(650 + _rng.nextInt(350));
    if (_closed) return;
    _pushMinute(
      roomId: roomId,
      milestoneId: milestoneId,
      alignedAt: alignedAt,
      track: MinuteTrack.scribe,
      kind: kind,
      authorId: scribeId,
      title: title,
      bullets: bullets,
      refMessageIds: refMessageIds,
      boardItemId: boardItemId,
      gitRef: gitRef,
    );
    _scribe = _scribe.copyWith(status: ScribeStatus.observing, lastAlignedAt: DateTime.now());
    _emit(ScribeStatusChanged(_scribe));
  }

  MinuteEntry _pushMinute({
    required String roomId,
    required String milestoneId,
    required DateTime alignedAt,
    required MinuteTrack track,
    required MinuteKind kind,
    required String authorId,
    required String title,
    required List<String> bullets,
    List<String> refMessageIds = const [],
    String? boardItemId,
    String? gitRef,
  }) {
    final list = _minutes[roomId] ??= [];
    final entry = MinuteEntry(
      id: newId('min'),
      roomId: roomId,
      seq: list.length + 1,
      milestoneId: milestoneId,
      alignedAt: alignedAt,
      track: track,
      kind: kind,
      authorId: authorId,
      title: title,
      bullets: bullets,
      refMessageIds: refMessageIds,
      boardItemId: boardItemId,
      gitRef: gitRef,
      createdAt: DateTime.now(),
    );
    list.add(entry);
    _emit(MinuteAppended(entry));
    return entry;
  }

  BoardSnapshot _ensureBoard(String roomId) {
    final existing = _boards[roomId];
    if (existing != null) return existing;
    final pid = _projectByRoom[roomId] ?? 'p-sync';
    final snap = BoardSnapshot(
      roomId: roomId,
      projectId: pid,
      goal: _rooms[roomId]?.name ?? '',
      git: _gitByProject[pid] ?? const GitState(),
      updatedAt: DateTime.now(),
    );
    _boards[roomId] = snap;
    return snap;
  }

  Future<BoardItem> _upsertMockBoardItem(
    String roomId, {
    String? id,
    required String title,
    required BoardItemStatus status,
    required String ownerId,
    required String summary,
    required String updatedBy,
  }) async {
    final snap = _ensureBoard(roomId);
    final now = DateTime.now();
    final items = List.of(snap.items);
    final idx = id == null ? -1 : items.indexWhere((x) => x.id == id);
    late final BoardItem item;
    if (idx < 0) {
      item = BoardItem(
        id: id ?? newId('bi'),
        roomId: roomId,
        title: title,
        status: status,
        ownerId: ownerId,
        summary: summary,
        priority: 3,
        updatedBy: updatedBy,
        updatedAt: now,
      );
      items.insert(0, item);
    } else {
      item = items[idx].copyWith(
        title: title,
        status: status,
        ownerId: ownerId,
        summary: summary,
        updatedBy: updatedBy,
        updatedAt: now,
        version: items[idx].version + 1,
      );
      items[idx] = item;
    }
    final next = snap.copyWith(focusItemId: item.id, items: items, updatedAt: now, version: snap.version + 1);
    _boards[roomId] = next;
    _emit(BoardChanged(next));
    return item;
  }

  // -------------------------------------------------------------------------
  // 一轮回合
  // -------------------------------------------------------------------------

  Future<void> _delayedTurn(Duration delay, _Turn t) async {
    final generation = _roomStops[t.roomId];
    await _sleep(delay.inMilliseconds);
    if (_closed || _cancelledInQueue(t)) return;
    if (generation != _roomStops[t.roomId]) {
      _patchDelivery(t.roomId, t.triggerId, t.memberId, DeliveryState.cancelled);
      return;
    }
    await _enqueueTurn(t);
  }

  bool _cancelledInQueue(_Turn t) {
    final source = _find(t.roomId, t.triggerId);
    return source == null || source.deliveries[t.memberId] == DeliveryState.cancelled;
  }

  /// 你在对话里要成员互相反驳 / 求助 / 交流时，演示成员自己点名（宿主里是成员调用 send_message）。
  /// 谁点名谁按消息里先后提到的名字定：“Carbon 去反驳 Astra”是 Carbon 质疑 Astra，“不确定就向 Sol 求助”是
  /// 被你问到的成员向 Sol 求助；没写名字时，各自作答由第一位点名第二位，单独提问点名桌上的下一位成员。
  static (String, _CallPlan)? _demoCall(SendMessageRequest r, String Function(String id) name, List<String> members) {
    if ((r.mode != SendMode.fanout && r.mode != SendMode.direct) || r.recipients.isEmpty) return null;
    final text = r.body;
    final intent = RegExp('反驳|质疑|辩|挑战|挑刺').hasMatch(text)
        ? CallIntent.challenge
        : RegExp('求助|请教|帮忙|帮帮').hasMatch(text)
            ? CallIntent.ask
            : RegExp('交流|互相|讨论一下|聊聊').hasMatch(text)
                ? CallIntent.talk
                : null;
    if (intent == null) return null;
    final lower = text.toLowerCase();
    int at(String id) => lower.indexOf(name(id).toLowerCase());
    final mentioned = [for (final id in {...r.recipients, ...members}) if (at(id) >= 0) id]
      ..sort((a, b) => at(a).compareTo(at(b)));
    final caller = mentioned.where(r.recipients.contains).firstOrNull ?? r.recipients.first;
    // 单独提问时只在消息里点了另一位成员的名字才演示，免得普通的“帮忙看看”也触发点名。
    final target = mentioned.where((id) => id != caller).firstOrNull ??
        (r.mode == SendMode.fanout ? r.recipients.where((id) => id != caller).firstOrNull : null);
    if (target == null) return null;
    final who = name(target);
    return (caller, _CallPlan(
      target: target,
      intent: intent,
      body: switch (intent) {
        CallIntent.challenge => '$who，你的方案默认单实例部署：多实例下本地缓存会各自过期，读到旧数据怎么办？'
            '请给出一致性怎么保证，或者说明为什么可以接受。',
        CallIntent.ask => '$who，断网重试的上限和退避间隔我拿不准，按你的经验应该定多少？',
        CallIntent.talk => '$who，我倾向先补幂等键再谈缓存，你那边怎么排优先级？',
      },
    ));
  }

  /// 演示：被点名的成员回应（交回发起者）；质疑 / 求助时再唤醒发起者跟进，结论交回给你。
  Future<void> _answerCall(String roomId, String caller, Message post, _CallPlan plan) async {
    final callerName = _name(caller);
    final replyId = await _enqueueTurn(_Turn(
      roomId: roomId,
      memberId: plan.target,
      triggerId: post.id,
      prompt: plan.body,
      replyTo: [caller],
      callBody: switch (plan.intent) {
        CallIntent.challenge => '$callerName 说得对，多实例下确实有问题。我修正一下：缓存条目带上版本号，'
            '写入时递增，读取发现版本落后就回源；单实例时退化成原来的做法。\n\n'
            '但我坚持不上分布式锁——这个场景读多写少，锁的代价比偶尔回源高。',
        CallIntent.ask => '建议上限 3 次、指数退避（0.5s → 1s → 2s），最后一次失败写入台账等人工处理。',
        CallIntent.talk => '同意先补幂等键，缓存可以放到下一轮再看。',
      },
      meta: {
        'callReply': {
          'callId': post.id,
          'caller': caller,
          'intent': plan.intent.name,
          'wakes': plan.expectReply,
          'origin': userId,
        },
      },
    ));
    if (replyId == null || !plan.expectReply || _closed) return;
    await _enqueueTurn(_Turn(
      roomId: roomId,
      memberId: caller,
      triggerId: replyId,
      prompt: _find(roomId, replyId)?.body ?? '',
      replyTo: const [userId],
      callBody: switch (plan.intent) {
        CallIntent.challenge => '接受 ${_name(plan.target)} 的修正：版本号校验能解决多实例的一致性，'
            '不加锁我也认可。结论：缓存带版本号，读到旧版本就回源。',
        _ => '按 ${_name(plan.target)} 的建议定下来了：重试 3 次、指数退避，失败写入台账。',
      },
      meta: {
        'callFollowUp': {'callId': post.id, 'replyId': replyId, 'with': plan.target, 'intent': plan.intent.name},
      },
    ));
  }

  Future<String?> _enqueueTurn(_Turn t) {
    final mid = t.memberId;
    final generation = _roomStops[t.roomId];
    final busy = (_inflight[mid] ?? 0) > 0;
    _inflight[mid] = (_inflight[mid] ?? 0) + 1;
    _patchDelivery(t.roomId, t.triggerId, mid, busy ? DeliveryState.queued : DeliveryState.delivered);
    if (busy) _setMember(mid, (m) => m.copyWith(queued: (_inflight[mid] ?? 1) - 1));

    final prev = _locks[mid] ?? Future<void>.value();
    final gate = Completer<void>();
    _locks[mid] = gate.future;
    return prev.then<String?>((_) {
      if (_cancelledInQueue(t)) return null;
      if (_roomStops[t.roomId] != generation) {
        _patchDelivery(t.roomId, t.triggerId, mid, DeliveryState.cancelled);
        return null;
      }
      return _performTurn(t, generation);
    }).whenComplete(() {
      _inflight[mid] = (_inflight[mid] ?? 1) - 1;
      _setMember(mid, (m) => m.copyWith(queued: max(0, (_inflight[mid] ?? 0) - 1)));
      gate.complete();
    });
  }

  Future<String?> _performTurn(_Turn t, int? generation) async {
    if (_closed) return null;
    final roomId = t.roomId;
    final mid = t.memberId;
    final script = _script(mid, t);
    _cancel[mid] = false;
    bool cancelled() => _cancel[mid] == true || _roomStops[roomId] != generation || _closed;

    _patchDelivery(roomId, t.triggerId, mid, DeliveryState.working);
    _setMember(mid, (m) => m.copyWith(status: MemberStatus.thinking, activity: script.activity));

    final msgId = newId('m');
    final member = _members[mid];
    final srcAuthor = _find(roomId, t.triggerId)?.authorId;
    final targets = t.replyTo ?? const [userId];
    _process.begin(
      roomId: roomId,
      turnKey: msgId,
      memberId: mid,
      projectId: _projectByRoom[roomId],
      sourceId: t.triggerId,
      sourceAuthorId: srcAuthor,
      targetMemberIds: targets,
      vendor: member?.vendor.name ?? 'openai',
      model: member?.model ?? '',
      cwd: _roster.cwdOf(roomId, mid),
      settings: _roster.settings(roomId, mid).effective,
    );
    _addMessage(Message(
      id: msgId,
      roomId: roomId,
      authorId: mid,
      to: t.replyTo ?? const [userId],
      replyToId: t.triggerId,
      createdAt: DateTime.now(),
      state: MessageState.streaming,
      processRef: ProcessRef(turnKey: msgId),
      meta: t.meta,
    ));
    await _sleep(240);
    _process.ready(msgId);

    // 计划：随工具推进逐项完成。
    final planItems = ['理解请求与上下文', for (final tool in script.tools) tool.title, '整理公开回复'];
    final planDone = <int>{};
    void plan(int running) => _process.step(
          msgId,
          group: 'plan',
          kind: 'plan',
          source: 'turn-plan',
          title: '执行计划',
          status: StepStatus.running,
          text: [
            for (var i = 0; i < planItems.length; i++)
              '[${planDone.contains(i) ? 'completed' : (i == running ? 'in_progress' : 'pending')}] ${planItems[i]}',
          ].join('\n'),
          attributes: {'items': planItems.length},
        );
    plan(0);

    // 公开摘要（流式）。
    final watch = Stopwatch()..start();
    for (final chunk in _chunks(script.thought, 5, 9)) {
      if (cancelled()) break;
      _emitDelta(roomId, msgId, thought: chunk);
      _process.step(msgId, group: 'progress', kind: 'summary', source: 'summary-0', title: '模型公开摘要', text: chunk, append: true);
      await _sleep(34 + _rng.nextInt(26));
    }
    _process.step(msgId, group: 'progress', kind: 'summary', source: 'summary-0', status: StepStatus.done);
    planDone.add(0);
    await _sleep(200);
    _patch(roomId, msgId, thinkingSeconds: max(2, watch.elapsed.inSeconds + 3 + _rng.nextInt(8)));

    var rejected = false;
    var ranCommand = false;
    for (var ti = 0; ti < script.tools.length; ti++) {
      final tool = script.tools[ti];
      if (cancelled()) break;
      plan(ti + 1);
      await _narrate(msgId, 'n$ti', _narrationBefore(tool));
      if (cancelled()) break;
      _setMember(mid, (m) => m.copyWith(status: MemberStatus.tool, activity: tool.title));
      var call = ToolCall(id: newId('t'), title: tool.title, kind: tool.kind, status: ToolStatus.running, detail: tool.detail);
      _patch(roomId, msgId, toolCall: call);
      final path = _pathOf(tool.title);
      final toolStep = _process.step(
        msgId,
        group: 'tools',
        kind: 'tool',
        source: call.id,
        title: tool.kind == ToolKind.execute ? (tool.detail ?? tool.title) : tool.title,
        status: StepStatus.running,
        attributes: {
          'toolKind': tool.kind.name,
          'cwd': _roster.cwdOf(roomId, mid),
          if (tool.kind == ToolKind.execute) 'command': tool.detail ?? tool.title,
          'path': ?path,
          ...?_mcpOf(tool.title),
        },
      );
      final started = DateTime.now();
      if (tool.kind == ToolKind.execute && !_alwaysAllow.contains(mid)) {
        call = call.copyWith(status: ToolStatus.pending);
        _patch(roomId, msgId, toolCall: call);
        final optionId = await _requestApproval(roomId, mid, tool, turnKey: msgId, toolStepId: toolStep);
        final allowed = optionId.startsWith('allow');
        if (!allowed || cancelled()) {
          rejected = true;
          _patch(roomId, msgId, toolCall: call.copyWith(status: ToolStatus.failed, detail: '${tool.detail} · 已拒绝'));
          _process.step(msgId, group: 'tools', kind: 'tool', source: call.id, status: StepStatus.rejected);
          planDone.add(ti + 1);
          continue;
        }
        call = call.copyWith(status: ToolStatus.running);
        _patch(roomId, msgId, toolCall: call);
        _setMember(mid, (m) => m.copyWith(status: MemberStatus.tool, activity: tool.title));
        ranCommand = true;
      }
      for (final line in _toolOutput(tool)) {
        if (cancelled()) break;
        _process.step(msgId, group: 'tools', kind: 'tool', source: call.id, text: '$line\n', append: true);
        await _sleep(80 + _rng.nextInt(110));
      }
      await _sleep(180 + _rng.nextInt(260));
      if (cancelled()) break;
      _patch(roomId, msgId, toolCall: call.copyWith(status: ToolStatus.done));
      _process.step(
        msgId,
        group: 'tools',
        kind: 'tool',
        source: call.id,
        status: StepStatus.done,
        attributes: {
          'durationMs': DateTime.now().difference(started).inMilliseconds,
          if (tool.kind == ToolKind.execute) 'exitCode': 0,
        },
      );
      if (tool.kind == ToolKind.edit) {
        _process.step(
          msgId,
          group: 'changes',
          kind: 'diff',
          source: 'turn-patch',
          title: '工作树差异',
          status: StepStatus.done,
          text: _mockDiff(path),
          attributes: {'files': path == null || path.startsWith('tests/') ? 2 : 1},
        );
      }
      planDone.add(ti + 1);
      await _narrate(msgId, 'r$ti', _narrationAfter(tool, ranCommand: ranCommand));
      // 像 Codex 的 thread/tokenUsage/updated：回合进行中也更新用量。
      _process.step(msgId, group: 'usage', kind: 'tokens', source: 'usage', title: '本轮用量', status: StepStatus.done,
          attributes: _partialUsage(ti + 1, script.tools.length));
    }

    if (!cancelled()) {
      plan(planItems.length - 1);
      _setMember(mid, (m) => m.copyWith(status: MemberStatus.streaming, activity: '正在回复'));
      final body = script.body(rejected: rejected, ranCommand: ranCommand);
      for (final chunk in _chunks(body, 3, 7)) {
        if (cancelled()) break;
        _emitDelta(roomId, msgId, text: chunk);
        await _sleep(16 + _rng.nextInt(20));
      }
      planDone.add(planItems.length - 1);
    }

    // 演示：答完后点名另一位成员（send_message 带 intent），对方的回应交回并唤醒自己跟进。
    if (t.call case final plan? when !cancelled()) {
      _setMember(mid, (m) => m.copyWith(status: MemberStatus.tool, activity: plan.intent.progress(_name(plan.target))));
      final stepId = newId('mcp');
      _process.step(
        msgId,
        group: 'tools',
        kind: 'tool',
        source: stepId,
        title: 'send_message',
        status: StepStatus.running,
        attributes: {
          'toolKind': 'mcp',
          'server': 'roundtable',
          'tool': 'send_message',
          'targetMemberIds': [plan.target],
          'callIntent': plan.intent.name,
        },
      );
      await _sleep(260);
      final post = Message(
        id: newId('post'),
        roomId: roomId,
        authorId: mid,
        to: [plan.target],
        replyToId: t.triggerId,
        createdAt: DateTime.now(),
        body: plan.body,
        deliveries: {plan.target: DeliveryState.queued},
        deliveryRecords: {plan.target: const DeliveryRecord(state: 'queued')},
        meta: {
          'producerTurnKey': msgId,
          'call': {
            'intent': plan.intent.name,
            'expectReply': plan.expectReply,
            'targets': [plan.target],
            'origin': userId,
          },
        },
      );
      _addMessage(post);
      _process.step(msgId, group: 'tools', kind: 'tool', source: stepId, status: StepStatus.done);
      unawaited(_answerCall(roomId, mid, post, plan));
    }

    final wasCancelled = cancelled();
    final answer = _find(roomId, msgId)?.body ?? '';
    if (!wasCancelled) {
      _process.step(msgId,
          group: 'plan',
          kind: 'plan',
          source: 'turn-plan',
          status: StepStatus.done,
          text: [for (final p in planItems) '[completed] $p'].join('\n'));
      _process.step(msgId, group: 'usage', kind: 'tokens', source: 'usage', title: '本轮用量', status: StepStatus.done, attributes: _usage(answer));
      _process.step(msgId,
          group: 'usage',
          kind: 'response',
          source: 'answer',
          title: '最终答复',
          status: StepStatus.done,
          attributes: {'characters': answer.length, 'messageId': msgId});
    }
    _process.finish(msgId, wasCancelled ? 'cancelled' : 'done');
    _patch(
      roomId,
      msgId,
      state: wasCancelled ? MessageState.cancelled : MessageState.done,
      processRef: ProcessRef(turnKey: msgId, summary: _process.summaryOf(msgId)),
    );
    _patchDelivery(roomId, t.triggerId, mid, wasCancelled ? DeliveryState.cancelled : DeliveryState.done, replyId: msgId);
    _setMember(mid, (m) => m.copyWith(status: MemberStatus.idle, activity: null, modelVerified: true));
    _cancel[mid] = false;
    if (wasCancelled) {
      _addEvent(roomId, '你取消了 ${_name(mid)} 的这一轮', const {'type': 'turn.cancel'});
      return null;
    }
    _touchRoom(roomId, '${_name(mid)}：${_firstLine(answer)}', countUnread: true);
    return msgId;
  }

  // -------------------------------------------------------------------------
  // 过程（演示）
  // -------------------------------------------------------------------------

  /// 公开进度稿（中途输出）：流式写入 progress/narration 步骤。
  Future<void> _narrate(String turnKey, String source, String? text) async {
    if (text == null || _closed) return;
    for (final chunk in _chunks(text, 4, 8)) {
      _process.step(turnKey, group: 'progress', kind: 'narration', source: source, title: '公开进度', text: chunk, append: true);
      await _sleep(28 + _rng.nextInt(26));
    }
    _process.step(turnKey, group: 'progress', kind: 'narration', source: source, status: StepStatus.done);
  }

  static String? _pathOf(String title) =>
      RegExp(r'([\w./-]+\.(?:py|md|dart|json|ya?ml|toml))').firstMatch(title)?.group(1);

  String? _narrationBefore(_ToolScript t) {
    final path = _pathOf(t.title);
    return switch (t.kind) {
      ToolKind.read => path == null ? '先读一下会议桌上的工作项，确认现在推进到哪一步。' : '先读一下 `$path`，确认现有实现。',
      ToolKind.search => '搜索调用点，确认改动的影响范围。',
      ToolKind.execute => '跑一下 `${t.detail ?? t.title}`，用实际结果验证。',
      ToolKind.edit => '开始改${path == null ? '代码' : ' `$path`'}，补上缺失的场景。',
      _ => null,
    };
  }

  String? _narrationAfter(_ToolScript t, {required bool ranCommand}) => switch (t.kind) {
        ToolKind.read => '读完了：回执在 `ack()` 里确认，失败路径还没有先查台账。',
        ToolKind.search => '共 3 处调用，都经过 `send_with_retry`，只改一处即可。',
        ToolKind.execute => ranCommand ? '命令执行完毕，结果符合预期。' : null,
        ToolKind.edit => '改动完成，差异已记录在“文件变更”里。',
        _ => null,
      };

  List<String> _toolOutput(_ToolScript t) {
    final cmd = t.detail ?? t.title;
    if (t.kind == ToolKind.execute && cmd.startsWith('pytest')) {
      return const [
        '\x1B[1m============================= test session starts =============================\x1B[0m',
        'platform win32 -- Python 3.13.1, pytest-8.3.4',
        'collected 3 items',
        '',
        'tests/test_retry.py::test_disconnect_before_write \x1B[32mPASSED\x1B[0m                  \x1B[32m[ 33%]\x1B[0m',
        'tests/test_retry.py::test_ack_lost_after_write \x1B[32mPASSED\x1B[0m                     \x1B[32m[ 66%]\x1B[0m',
        'tests/test_retry.py::test_consecutive_timeouts \x1B[32mPASSED\x1B[0m                     \x1B[32m[100%]\x1B[0m',
        '',
        '\x1B[32m============================== \x1B[1m3 passed\x1B[22m in 0.52s ==============================\x1B[0m',
      ];
    }
    final mcp = _mcpOf(t.title);
    if (mcp != null) {
      return const [
        '{"goal": "给文件同步工具设计幂等重试机制", "version": 8,',
        ' "items": [{"title": "补齐双场景单测并执行回归", "status": "review", "owner": "sol"},',
        '           {"title": "连续超时 30s 退避上限压测", "status": "todo", "owner": "sol"}],',
        ' "focusItemId": "bi-tests"}',
      ];
    }
    return switch (t.kind) {
      ToolKind.execute => [
          '\$ $cmd',
          'round 01/50  drop-ack  writes=1  lookups=1  \x1B[32mok\x1B[0m',
          'round 10/50  drop-ack  writes=1  lookups=1  \x1B[32mok\x1B[0m',
          'round 25/50  drop-ack  writes=1  lookups=2  \x1B[33mretry\x1B[0m',
          'round 50/50  drop-ack  writes=1  lookups=1  \x1B[32mok\x1B[0m',
          '\x1B[1msummary:\x1B[0m 50 rounds, duplicate writes = \x1B[1;32m0\x1B[0m',
        ],
      ToolKind.search => const [
          'src/sync/upload.py:42    send_with_retry(client, chunk, ledger)',
          'src/sync/rename.py:17    send_with_retry(client, op, ledger)',
          'src/sync/delete.py:9     send_with_retry(client, op, ledger)',
        ],
      _ => const [],
    };
  }

  /// Codex 的文件变更格式：逐个文件“路径一行 + 该文件的 diff”拼接。
  String _mockDiff(String? path) {
    final p = path ?? 'tests/test_retry.py';
    final test = '$p\n@@ -24,3 +24,12 @@\n     assert client.lookups == 1\n+\n+\n+@pytest.mark.asyncio\n'
        '+async def test_consecutive_timeouts():\n+    """连续超时：退避上限 30 秒。"""\n+    client = FlakyClient(timeouts=6)\n'
        '+    ack = await send_with_retry(client, {"op": "put", "key": "c"}, MemoryLedger())\n+    assert ack["ok"]\n+    assert max(client.sleeps) <= 30';
    if (!p.startsWith('tests/')) return test;
    return '$test\nsrc/sync/retry.py\n@@ -41,4 +41,5 @@\n def backoff(attempt):\n-    return min(2 ** attempt, 60)\n'
        '+    # 连续超时：退避上限 30 秒，避免长时间阻塞重试队列\n+    return min(2 ** attempt, 30)\n \n \n';
  }

  /// 圆桌工具（宿主的 roundtable MCP 服务）。
  static Json? _mcpOf(String title) {
    for (final tool in const ['board_get', 'board_upsert_item', 'minutes_append', 'minutes_list']) {
      if (title.contains(tool)) return {'nativeType': 'mcpToolCall', 'server': 'roundtable', 'tool': tool};
    }
    return null;
  }

  /// 回合进行中的用量：随步骤增长。
  Json _partialUsage(int done, int total) {
    final input = 3200 + done * 2600 + _rng.nextInt(400);
    final reasoning = 40 + done * 60;
    final out = 60 + done * 90 + reasoning;
    return {
      'inputTokens': input,
      'cachedInputTokens': input ~/ 2,
      'outputTokens': out,
      'reasoningOutputTokens': reasoning,
      'totalTokens': input + out,
    };
  }

  Json _usage(String body) {
    // 与 Codex 的口径一致：输出 token 已包含推理部分。
    final reasoning = 120 + _rng.nextInt(600);
    final out = 180 + body.length ~/ 2 + _rng.nextInt(240) + reasoning;
    final input = 6000 + _rng.nextInt(9000);
    return {
      'inputTokens': input,
      'cachedInputTokens': input ~/ 2,
      'outputTokens': out,
      'reasoningOutputTokens': reasoning,
      'totalTokens': input + out,
    };
  }

  static Json _settingsFor(String mid) => switch (mid) {
        'astra' => const {'reasoningEffort': 'high', 'accessMode': 'inherit', 'approvalPolicy': 'on-request'},
        'sol' => const {'reasoningEffort': 'medium', 'accessMode': 'workspace-write', 'approvalPolicy': 'on-request'},
        'carbon' => const {'agyMode': 'default', 'accessMode': 'inherit'},
        _ => const {'reasoningEffort': 'low', 'accessMode': 'inherit'},
      };

  /// 给种子消息补上历史过程，使演示一打开就能看到折叠卡与 0.7 摘要。
  void _seedProcesses() {
    for (final entry in _messages.entries) {
      final roomId = entry.key;
      final list = entry.value;
      for (var i = 0; i < list.length; i++) {
        final m = list[i];
        if (m.isUser || m.isEvent || m.authorId == systemId) continue;
        _seedProcess(roomId, m);
        list[i] = m.copyWith(processRef: ProcessRef(turnKey: m.id, summary: _process.summaryOf(m.id)));
      }
    }
    // 本设备上次展开过 Carbon 的这一轮（折叠偏好由宿主按设备保存）。
    _process.setView('m3', const ProcessView(collapsed: false, groups: {'progress': false, 'tools': false}));
  }

  void _seedProcess(String roomId, Message m) {
    final member = _members[m.authorId];
    final tools = m.toolCalls;
    final cwd = _roster.cwdOf(roomId, m.authorId);
    var t = m.createdAt.subtract(Duration(seconds: (m.thinkingSeconds ?? 5) + tools.length * 6 + 7));
    DateTime tick(int ms) => t = t.add(Duration(milliseconds: ms));
    final key = m.id;
    _process.begin(
      roomId: roomId,
      turnKey: key,
      memberId: m.authorId,
      projectId: _projectByRoom[roomId],
      sourceId: m.replyToId,
      sourceAuthorId: m.replyToId == null ? null : _find(roomId, m.replyToId!)?.authorId,
      targetMemberIds: m.to,
      vendor: member?.vendor.name ?? 'openai',
      model: member?.model ?? '',
      cwd: cwd,
      settings: _settingsFor(m.authorId),
      at: t,
    );
    _process.ready(key, at: tick(1100));
    final planItems = ['理解请求与上下文', for (final c in tools) c.title, '整理公开回复'];
    final waiting = tools.any((c) => c.status == ToolStatus.pending);
    _process.step(key,
        group: 'plan',
        kind: 'plan',
        source: 'turn-plan',
        title: '执行计划',
        status: waiting ? StepStatus.running : StepStatus.done,
        text: [
          for (var i = 0; i < planItems.length; i++)
            '[${waiting && i == planItems.length - 2 ? 'in_progress' : (waiting && i == planItems.length - 1 ? 'pending' : 'completed')}] ${planItems[i]}',
        ].join('\n'),
        attributes: {'items': planItems.length},
        at: tick(300));
    if (m.thoughts.isNotEmpty) {
      _process.step(key,
          group: 'progress',
          kind: 'summary',
          source: 'summary-0',
          title: '模型公开摘要',
          status: StepStatus.done,
          text: m.thoughts,
          at: tick((m.thinkingSeconds ?? 4) * 1000));
    }
    for (var i = 0; i < tools.length; i++) {
      final c = tools[i];
      final narration = switch (c.kind) {
        ToolKind.read => '先读 ${c.title.replaceFirst('读取 ', '')}，确认现有实现。',
        ToolKind.search => '搜索调用方，评估改动的影响范围。',
        ToolKind.execute => '用 `${c.detail ?? c.title}` 跑一遍，拿真实数据验证。',
        ToolKind.edit => '开始改动：${c.title}。',
        _ => null,
      };
      if (narration != null) {
        _process.step(key,
            group: 'progress', kind: 'narration', source: 'n$i', title: '公开进度', status: StepStatus.done, text: narration, at: tick(700));
      }
      final sid = _process.step(
        key,
        group: 'tools',
        kind: 'tool',
        source: c.id,
        title: c.kind == ToolKind.execute ? (c.detail ?? c.title) : c.title,
        status: StepStatus.running,
        attributes: {
          'toolKind': c.kind.name,
          'cwd': cwd,
          if (c.kind == ToolKind.execute) 'command': c.detail ?? c.title,
        },
        at: tick(300),
      );
      if (c.status == ToolStatus.pending) {
        final aid = _approvals[roomId]?.where((a) => a.isPending && a.memberId == m.authorId).firstOrNull?.id;
        if (aid != null) {
          final asid = _process.step(key,
              group: 'approvals',
              kind: 'approval',
              source: aid,
              title: '等待操作审批',
              status: StepStatus.waiting,
              text: c.detail,
              attributes: {'approvalId': aid, 'action': '执行命令', 'cwd': cwd},
              parentId: sid,
              at: tick(200));
          _approvalSteps[aid] = (key, asid);
        }
        continue;
      }
      final output = switch (c.kind) {
        ToolKind.execute when (c.detail ?? '').contains('sync.sim') => '\$ ${c.detail}\n'
            'round 01/50  drop-ack  writes=2  lookups=0  DUPLICATE\n'
            'round 07/50  drop-ack  writes=1  lookups=0  ok\n'
            'round 23/50  drop-ack  writes=2  lookups=0  DUPLICATE\n'
            'round 50/50  drop-ack  writes=1  lookups=0  ok\n'
            'summary: 50 rounds, duplicate writes = 11',
        ToolKind.search => 'src/sync/upload.py:42    send_with_retry(client, chunk)\n'
            'src/sync/rename.py:17    send_with_retry(client, op)\n'
            'src/sync/delete.py:9     send_with_retry(client, op)',
        _ => null,
      };
      _process.step(key,
          group: 'tools',
          kind: 'tool',
          source: c.id,
          status: c.status == ToolStatus.failed ? StepStatus.failed : StepStatus.done,
          text: output,
          attributes: {if (c.kind == ToolKind.execute) 'exitCode': 0},
          at: tick(900 + i * 1600));
    }
    for (final aid in m.artifactIds) {
      final a = _artifacts[roomId]?.where((x) => x.id == aid).firstOrNull;
      if (a == null || a.diff == null) continue;
      _process.step(key,
          group: 'changes',
          kind: 'diff',
          source: aid,
          title: a.title,
          status: StepStatus.done,
          text: a.diff,
          attributes: {'artifactId': aid, 'additions': a.additions, 'deletions': a.deletions},
          at: tick(400));
    }
    if (waiting) return;
    _process.step(key, group: 'usage', kind: 'tokens', source: 'usage', title: '本轮用量', status: StepStatus.done, attributes: _usage(m.body), at: tick(300));
    _process.step(key,
        group: 'usage',
        kind: 'response',
        source: 'answer',
        title: '最终答复',
        status: StepStatus.done,
        attributes: {'characters': m.body.length, 'messageId': m.id},
        at: tick(200));
    _process.finish(key, 'done', at: m.createdAt);
  }

  Future<String> _requestApproval(String roomId, String memberId, _ToolScript tool, {String? turnKey, String? toolStepId}) {
    final a = ApprovalRequest(
      id: newId('ap'),
      roomId: roomId,
      memberId: memberId,
      action: '执行命令',
      detail: tool.detail ?? tool.title,
      cwd: _roster.cwdOf(roomId, memberId),
      reason: tool.reason,
      createdAt: DateTime.now(),
      options: Seed.standardOptions(),
    );
    (_approvals[roomId] ??= []).add(a);
    if (turnKey != null) {
      final sid = _process.step(turnKey,
          group: 'approvals',
          kind: 'approval',
          source: a.id,
          title: '等待操作审批',
          status: StepStatus.waiting,
          text: a.detail,
          attributes: {'approvalId': a.id, 'action': a.action, 'cwd': a.cwd ?? ''},
          parentId: toolStepId);
      _approvalSteps[a.id] = (turnKey, sid);
    }
    _setMember(memberId, (m) => m.copyWith(status: MemberStatus.awaitingApproval, activity: '等待批准：${a.detail}'));
    final c = Completer<String>();
    _approvalWaiters[a.id] = c;
    _emit(ApprovalRequested(a));
    return c.future;
  }

  Future<void> _seedFollowUp(bool allowed) async {
    const roomId = 'r-retry';
    const call = ToolCall(
      id: 'tc-sol-pytest',
      title: '运行测试',
      kind: ToolKind.execute,
      status: ToolStatus.running,
      detail: 'pytest -q tests/test_retry.py',
    );
    if (!allowed) {
      _process.step('m5', group: 'tools', kind: 'tool', source: 'tc-sol-pytest', status: StepStatus.rejected);
      _process.finish('m5', 'done');
      _patch(roomId, 'm5', toolCall: call.copyWith(status: ToolStatus.failed, detail: 'pytest -q tests/test_retry.py · 已拒绝'));
      _setMember('sol', (m) => m.copyWith(status: MemberStatus.idle, activity: null));
      await _sleep(500);
      await _postScripted(roomId, 'sol', 'm5', '好的，测试先不运行。你可以在本机手动执行 `pytest -q tests/test_retry.py`，结果贴回群里我来核对。');
      return;
    }
    _setMember('sol', (m) => m.copyWith(status: MemberStatus.tool, activity: '运行测试'));
    _patch(roomId, 'm5', toolCall: call);
    for (final line in const [
      '============================= test session starts =============================',
      'collected 2 items',
      '',
      'tests/test_retry.py::test_disconnect_before_write PASSED                  [ 50%]',
      'tests/test_retry.py::test_ack_lost_after_write PASSED                     [100%]',
      '',
      '============================== 2 passed in 0.41s ==============================',
    ]) {
      _process.step('m5', group: 'tools', kind: 'tool', source: 'tc-sol-pytest', text: '$line\n', append: true);
      await _sleep(160);
    }
    _process.step('m5', group: 'tools', kind: 'tool', source: 'tc-sol-pytest', status: StepStatus.done, attributes: {'exitCode': 0});
    _process.step('m5', group: 'plan', kind: 'plan', source: 'turn-plan', status: StepStatus.done,
        text: '[completed] 理解请求与上下文\n[completed] 新建 tests/test_retry.py\n[completed] 运行测试\n[completed] 整理公开回复');
    _process.step('m5', group: 'usage', kind: 'tokens', source: 'usage', title: '本轮用量', status: StepStatus.done, attributes: _usage('2 passed'));
    _process.finish('m5', 'done');
    _patch(roomId, 'm5', toolCall: call.copyWith(status: ToolStatus.done, detail: 'pytest -q tests/test_retry.py · 2 passed'));
    _setMember('sol', (m) => m.copyWith(status: MemberStatus.idle, activity: null));
    final task = _tasks[roomId];
    if (task != null) {
      _setTask(task.copyWith(criteria: [for (final c in task.criteria) Criterion(c.text, done: true)]));
    }
    await _upsertMockBoardItem(
      roomId,
      id: 'bi-tests',
      title: '补齐双场景单测并执行回归',
      status: BoardItemStatus.done,
      ownerId: 'sol',
      summary: 'pytest 2 passed in 0.41s，全部完成条件已满足',
      updatedBy: 'sol',
    );
    final msgId = await _postScripted(
      roomId,
      'sol',
      'm5',
      '测试通过：`2 passed in 0.41s`。\n\n'
          '- 写入前断网：重发 1 次，服务端 1 条记录 ✓\n'
          '- 写入后丢回执：查询 1 次，没有重发 ✓\n\n'
          '三个完成条件都满足了，请你决定是否合并。',
    );
    await _recordDualTrackHandoff(
      roomId: roomId,
      fromId: 'sol',
      toId: userId,
      messageId: msgId,
      boardItemId: 'bi-tests',
      kind: MinuteKind.artifact,
      title: '双场景测试全部通过（2 passed）',
      bullets: const ['写入前断网与写入后丢回执均验证通过', '工作区改动已就绪，可合并至主分支'],
    );
  }

  Future<String> _postScripted(String roomId, String mid, String replyTo, String body) async {
    final id = newId('m');
    // 演示里成员状态是全局的：成员正在别的圆桌干活时，脚本消息不改它的状态。
    final ownsStatus = _members[mid]?.status == MemberStatus.idle;
    if (ownsStatus) _setMember(mid, (m) => m.copyWith(status: MemberStatus.streaming, activity: '正在回复'));
    final member = _members[mid];
    _process.begin(
      roomId: roomId,
      turnKey: id,
      memberId: mid,
      projectId: _projectByRoom[roomId],
      sourceId: replyTo,
      sourceAuthorId: _find(roomId, replyTo)?.authorId,
      targetMemberIds: const [userId],
      vendor: member?.vendor.name ?? 'openai',
      model: member?.model ?? '',
      cwd: _roster.cwdOf(roomId, mid),
      settings: _settingsFor(mid),
    );
    _addMessage(Message(
      id: id,
      roomId: roomId,
      authorId: mid,
      to: const [userId],
      replyToId: replyTo,
      createdAt: DateTime.now(),
      state: MessageState.streaming,
      thinkingSeconds: 2,
      processRef: ProcessRef(turnKey: id),
    ));
    _process.ready(id);
    await _narrate(id, 'n0', '核对上一步的结果，整理成结论。');
    for (final chunk in _chunks(body, 2, 6)) {
      _emitDelta(roomId, id, text: chunk);
      await _sleep(20 + _rng.nextInt(24));
    }
    _process.step(id, group: 'usage', kind: 'tokens', source: 'usage', title: '本轮用量', status: StepStatus.done, attributes: _usage(body));
    _process.step(id, group: 'usage', kind: 'response', source: 'answer', title: '最终答复', status: StepStatus.done, attributes: {'characters': body.length, 'messageId': id});
    _process.finish(id, 'done');
    _patch(roomId, id, state: MessageState.done, processRef: ProcessRef(turnKey: id, summary: _process.summaryOf(id)));
    if (ownsStatus) _setMember(mid, (m) => m.copyWith(status: MemberStatus.idle, activity: null));
    _touchRoom(roomId, '${_name(mid)}：${_firstLine(body)}', countUnread: true);
    return id;
  }

  void _ambientMessage() {
    if (_closed || _activeRoom == 'r-resume') return;
    unawaited(_postScripted(
      'r-resume',
      'carbon',
      'rs3',
      '补充测了一下弱网：分块 8 MB 时重传开销下降约 60%，自适应方案可行。',
    ));
  }

  // -------------------------------------------------------------------------
  // 台词
  // -------------------------------------------------------------------------

  _Script _script(String mid, _Turn t) {
    final p = _firstLine(t.prompt, max: 18);
    if (t.callBody case final body?) {
      return _Script(
        activity: CallReply.of(t.meta) != null ? '回应点名' : '跟进回应',
        thought: '先看清对方说的「$p」，再决定接受、坚持还是修正。',
        tools: const [_ToolScript('查阅原文 get_message', ToolKind.read)],
        body: ({rejected = false, ranCommand = false}) => body,
      );
    }
    if (t.debateBody case final body?) {
      return _Script(
        activity: '圆桌讨论',
        thought: '围绕「$p」整理论据，先复述对方最强的观点，再挑最薄弱的论点回应。',
        tools: const [_ToolScript('查阅讨论原文 get_message', ToolKind.read)],
        body: ({rejected = false, ranCommand = false}) => body,
      );
    }
    final tail = t.next != null ? '请 ${_name(t.next!)} 接着发表意见。' : '以上已同步到会议桌与纪要，请你拍板。';
    switch (mid) {
      case 'astra':
        return _Script(
          activity: t.discussionMode ? '圆桌发言' : '拟定方案',
          thought: '先确认目标和约束：$p。把会议桌卡片拆成可验证的步骤，方便其他成员挑战。',
          tools: const [
            _ToolScript('读取跟踪面板 board_get', ToolKind.read),
            _ToolScript('搜索相关调用', ToolKind.search, detail: 'send_with_retry · 3 处'),
          ],
          body: ({rejected = false, ranCommand = false}) => '收到：「$p」。我先抛一个收敛方案：\n\n'
              '1. 把关键改动拆成原子任务挂上跟踪面板\n'
              '2. 所有对外写入带 `request_id`，并确保并发写入幂等\n'
              '3. 交接时调用 `minutes_append` 与书记员时间对齐\n\n'
              '$tail',
        );
      case 'carbon':
        return _Script(
          activity: t.discussionMode ? '交叉复核' : '复核异常路径',
          thought: '从断网、并发冲突、重复投递三个角度看「$p」。重点核查边界条件。',
          tools: t.discussionMode
              ? const [
                  _ToolScript('读取跟踪面板 board_get', ToolKind.read),
                  _ToolScript('核查 src/sync/transport.py', ToolKind.read),
                ]
              : const [
                  _ToolScript('读取 src/sync/transport.py', ToolKind.read),
                  _ToolScript('运行断网模拟', ToolKind.execute,
                      detail: 'python -m sync.sim --drop-ack --rounds 50', reason: '验证回执丢失时是否会重复写入'),
                ],
          body: ({rejected = false, ranCommand = false}) => '我从异常路径复核了「$p」：\n\n'
              '- **风险**：回执丢失时若不先查台账，仍可能重复写入\n'
              '- **建议**：把请求编号与写入结果一并持久化，并记录到双轨纪要\n'
              '- **协同**：多专题圆桌共用同一份 Git，并行改动通过 Worktree 隔离防冲突\n\n'
              '${rejected ? '模拟命令被拒绝，以上结论来自静态阅读。\n\n' : ranCommand ? '模拟 50 轮，修正后没有出现重复写入。\n\n' : ''}'
              '$tail',
        );
      case 'sol':
        return _Script(
          activity: t.discussionMode ? '补充验收视角' : '整理测试',
          thought: '把前面的讨论落成可执行的检查项，确认每个边界都有对应测试与纪要留痕。',
          tools: t.discussionMode
              ? const [_ToolScript('核对 tests/test_retry.py', ToolKind.read)]
              : const [
                  _ToolScript('更新 tests/test_retry.py', ToolKind.edit, detail: '+12'),
                  _ToolScript('运行测试', ToolKind.execute, detail: 'pytest -q tests/test_retry.py', reason: '运行新增的检查项'),
                ],
          body: ({rejected = false, ranCommand = false}) => '我把「$p」整理成可执行检查项：\n\n'
              '- [x] 写入前断网：只重发一次，服务端 1 条记录\n'
              '- [x] 写入后丢回执：重连先查编号，不再重发\n'
              '- [ ] 连续超时：退避上限 30 秒（已挂上跟踪面板待补）\n\n'
              '${rejected ? '测试未运行：命令被拒绝。\n\n' : ranCommand ? '测试结果：`3 passed in 0.52s`\n\n' : ''}'
              '$tail',
        );
    }
    final role = _roster.profiles[mid]?.description ?? '';
    return _Script(
      activity: '处理中',
      thought: role.isEmpty ? '阅读上下文，整理回复。' : '阅读上下文，按职责（$role）整理回复。',
      tools: const [_ToolScript('读取跟踪面板 board_get', ToolKind.read)],
      body: ({rejected = false, ranCommand = false}) => role.isEmpty
          ? '收到：「$p」。\n\n$tail'
          : '收到：「$p」。我按自己的职责（$role）过了一遍：\n\n'
              '- 结论和依据已挂到跟踪面板\n'
              '- 还需要核对的事项写进了纪要\n\n'
              '$tail',
    );
  }

  // -------------------------------------------------------------------------
  // 成员档案、圆桌名单与工作目录
  // -------------------------------------------------------------------------

  @override
  Future<List<MemberProfile>> listProfiles({bool includeArchived = false}) async {
    await _sleep(60);
    return _roster.list(includeArchived);
  }

  @override
  Future<MemberProfile> getProfile(String memberId) async {
    await _sleep(40);
    return _roster.get(memberId);
  }

  @override
  Future<MemberProfile> createProfile(ProfileDraft draft) async {
    await _sleep(120);
    return _roster.create(draft);
  }

  @override
  Future<MemberProfile> updateProfile(String memberId, Json patch, {required String etag}) async {
    await _sleep(100);
    return _roster.update(memberId, patch, etag);
  }

  @override
  Future<ModelCatalog> modelCatalog(Vendor vendor, {bool refresh = false}) async {
    await _sleep(refresh ? 650 : 60);
    return _roster.catalog(vendor, refresh);
  }

  @override
  Future<Member> inviteMember(String roomId, {String? memberId, ProfileDraft? profile, WorkspaceTarget? workspace}) async {
    await _sleep(220);
    return _roster.invite(roomId, memberId: memberId, profile: profile, workspace: workspace);
  }

  @override
  Future<void> removeMember(String roomId, String memberId, {required String etag}) async {
    await _sleep(160);
    _roster.remove(roomId, memberId, etag);
  }

  @override
  Future<List<MemberWorkspace>> roomWorkspaces(String roomId) async {
    await _sleep(80);
    return _roster.roomWorkspaces(roomId);
  }

  @override
  Future<MemberWorkspace> memberWorkspace(String roomId, String memberId) async {
    await _sleep(40);
    return _roster.workspace(roomId, memberId);
  }

  @override
  Future<MemberWorkspace> setWorkspace(
    String roomId,
    String memberId,
    WorkspaceTarget target, {
    required String etag,
    bool newSession = false,
  }) async {
    await _sleep(200);
    return _roster.setWorkspace(roomId, memberId, target, etag, newSession);
  }

  @override
  Future<MemberWorkspace> verifyWorkspace(String roomId, String memberId) async {
    await _sleep(700);
    return _roster.verify(roomId, memberId);
  }

  @override
  Future<List<MemberWorkspace>> verifyRoomWorkspaces(String roomId) async {
    await _sleep(450);
    return _roster.verifyAll(roomId);
  }

  @override
  Future<List<PastSession>> pastSessions(String roomId, String memberId) async {
    await _sleep(60);
    return _roster.past(roomId, memberId);
  }

  @override
  Future<MemberWorkspace> restorePastSession(
    String roomId,
    String memberId,
    String sessionId, {
    required String etag,
  }) async {
    await _sleep(180);
    return _roster.restorePastSession(roomId, memberId, sessionId, etag);
  }

  @override
  Future<DirListing> listDirectory(String projectId, String path,
      {int offset = 0, int limit = 200, String? type, String? query}) async {
    await _sleep(50);
    final listing = _roster.listDirectory(projectId, path);
    final items = type == 'directory' && (query == null || query.isEmpty)
        ? listing.items
        : demoDirectoryEntries(projectId, listing.path, _roster.directories(projectId), type: type, query: query);
    final end = min(offset + limit, items.length);
    return DirListing(
      path: listing.path,
      items: items.skip(offset).take(limit).toList(),
      nextOffset: end < items.length ? end : null,
      total: items.length,
    );
  }

  @override
  Future<FileSearchResult> searchProjectFiles(String projectId, String query,
      {String? path, String? type, int limit = 50}) async {
    await _sleep(30);
    _roster.listDirectory(projectId, path ?? '');
    return demoSearch(projectId, _roster.directories(projectId), query, path: path, type: type, limit: limit);
  }

  @override
  Future<HostDirListing> browseHostDirectories(String? path, {bool hidden = false}) async {
    await Future<void>.delayed(const Duration(milliseconds: 120));
    return demoHostFolders(path, projects: [for (final p in _projects) (id: p.id, name: p.name, path: p.path)], hidden: hidden);
  }

  @override
  Future<String> makeDirectory(String projectId, String path) async {
    await _sleep(80);
    return _roster.makeDirectory(projectId, path);
  }

  @override
  Future<AgentSettings> agentSettings(String roomId, String memberId) async {
    await _sleep(50);
    return _roster.settings(roomId, memberId);
  }

  @override
  Future<AgentSettings> updateAgentSettings(String roomId, String memberId, Json patch, {required String etag}) async {
    await _sleep(500);
    return _roster.updateSettings(roomId, memberId, patch, etag);
  }

  @override
  Future<AgentOptions> agentOptions(Vendor vendor, String model, {bool refresh = false, String? vendorId}) async {
    if (vendorId?.startsWith('acp:') == true) {
      final profile = _collab.acpProfiles.where((p) => p.effectiveVendor == vendorId).firstOrNull;
      if (profile == null || !profile.models.contains(model)) {
        throw const BackendException('模型不在配置中', status: 400, code: 'unsupported_model');
      }
      return AgentOptions(vendor: vendor, model: model, accessModes: [
        'inherit', 'workspace-write', if (profile.readOnlyArgs != null) 'read-only',
      ]);
    }
    await _sleep(refresh ? 600 : 60);
    return _roster.options(vendor, model);
  }

  // -------------------------------------------------------------------------
  // 存储与事件辅助
  // -------------------------------------------------------------------------

  void _emit(BackendEvent e) {
    if (!_closed) _events.add(e);
  }

  Message? _find(String roomId, String id) {
    final list = _messages[roomId];
    if (list == null) return null;
    for (var i = list.length - 1; i >= 0; i--) {
      if (list[i].id == id) return list[i];
    }
    return null;
  }

  void _replace(String roomId, Message m) {
    final list = _messages[roomId];
    if (list == null) return;
    final i = list.lastIndexWhere((x) => x.id == m.id);
    if (i >= 0) list[i] = m;
  }

  void _addMessage(Message m) {
    (_messages[m.roomId] ??= []).add(m);
    _emit(MessageCreated(m));
  }

  void _addEvent(String roomId, String text, Json meta) => _addMessage(Message(
        id: newId('e'),
        roomId: roomId,
        authorId: systemId,
        createdAt: DateTime.now(),
        kind: MessageKind.event,
        body: text,
        meta: meta,
      ));

  void _emitDelta(String roomId, String id, {String text = '', String thought = ''}) {
    final m = _find(roomId, id);
    if (m == null) return;
    final offset = m.body.length;
    final nextRev = m.revision + 1;
    final now = DateTime.now();
    _replace(roomId, m.copyWith(body: m.body + text, thoughts: m.thoughts + thought, revision: nextRev, updatedAt: now));
    _emit(MessageDelta(
      roomId: roomId,
      messageId: id,
      text: text,
      thought: thought,
      offset: text.isNotEmpty ? offset : null,
      revision: nextRev,
      updatedAt: now,
    ));
  }

  void _patch(
    String roomId,
    String id, {
    MessageState? state,
    int? thinkingSeconds,
    ToolCall? toolCall,
    ProcessRef? processRef,
  }) {
    final m = _find(roomId, id);
    if (m == null) return;
    var tools = m.toolCalls;
    if (toolCall != null) {
      final i = tools.indexWhere((x) => x.id == toolCall.id);
      tools = i < 0 ? [...tools, toolCall] : [for (final x in tools) x.id == toolCall.id ? toolCall : x];
    }
    final nextRev = m.revision + 1;
    final now = DateTime.now();
    _replace(
      roomId,
      m.copyWith(
        state: state,
        thinkingSeconds: thinkingSeconds ?? m.thinkingSeconds,
        toolCalls: tools,
        processRef: processRef ?? m.processRef,
        revision: nextRev,
        updatedAt: now,
      ),
    );
    _emit(MessagePatched(
      roomId: roomId,
      messageId: id,
      state: state,
      thinkingSeconds: thinkingSeconds,
      toolCall: toolCall,
      processRef: processRef,
      revision: nextRev,
      updatedAt: now,
    ));
  }

  void _patchDelivery(String roomId, String messageId, String memberId, DeliveryState s, {String? replyId}) {
    final m = _find(roomId, messageId);
    if (m == null) return;
    final d = {...m.deliveries, memberId: s};
    final prevRec = m.deliveryRecords[memberId];
    final nextRec = DeliveryRecord(
      state: s.name,
      replyId: replyId ?? prevRec?.replyId,
      updatedAt: DateTime.now(),
    );
    final dr = {...m.deliveryRecords, memberId: nextRec};
    final nextRev = m.revision + 1;
    _replace(roomId, m.copyWith(deliveries: d, deliveryRecords: dr, revision: nextRev, updatedAt: DateTime.now()));
    _emit(MessagePatched(
      roomId: roomId,
      messageId: messageId,
      deliveries: {memberId: s},
      deliveryRecords: {memberId: nextRec},
      revision: nextRev,
      updatedAt: DateTime.now(),
    ));
  }

  void _setMember(String id, Member Function(Member m) f) {
    final m = _members[id];
    if (m == null) return;
    final next = f(m);
    _members[id] = next;
    _emit(MemberChanged(next));
  }

  void _setTask(TaskInfo t) {
    _tasks[t.roomId] = t;
    _emit(TaskChanged(t));
  }

  void _touchRoom(String roomId, String preview, {bool countUnread = false}) {
    final room = _rooms[roomId];
    if (room == null) return;
    final unread = countUnread && _activeRoom != roomId ? room.unread + 1 : room.unread;
    _rooms[roomId] = room.copyWith(lastPreview: preview, lastAt: DateTime.now(), unread: unread);
    _emit(RoomChanged(_rooms[roomId]!));
  }

  String _name(String id) => id == userId ? '你' : (id == scribeId ? '轻量书记员' : (_members[id]?.name ?? id));

  static String _firstLine(String s, {int max = 32}) {
    final line = s.trim().split('\n').first.replaceAll(RegExp(r'[`*#>]'), '').trim();
    return line.length <= max ? line : '${line.substring(0, max)}…';
  }

  Iterable<String> _chunks(String s, int minLen, int maxLen) sync* {
    var i = 0;
    while (i < s.length) {
      final n = minLen + _rng.nextInt(maxLen - minLen + 1);
      final end = min(s.length, i + n);
      yield s.substring(i, end);
      i = end;
    }
  }

  Future<void> _sleep(int ms) => Future<void>.delayed(Duration(milliseconds: ms));
}

class _Turn {
  const _Turn({
    required this.roomId,
    required this.memberId,
    required this.triggerId,
    required this.prompt,
    this.replyTo,
    this.next,
    this.discussionMode = false,
    this.debateBody,
    this.callBody,
    this.meta = const {},
    this.call,
  });
  final String roomId;
  final String memberId;
  final String triggerId;
  final String prompt;
  final List<String>? replyTo;
  final String? next;
  final bool discussionMode;

  /// 讨论协议回合的正文（模拟成员按阶段发言）。
  final String? debateBody;

  /// 成员点名往来里的回应 / 跟进正文。
  final String? callBody;

  /// 回复消息的 meta（callReply / callFollowUp）。
  final Json meta;

  /// 这一回合答完后要点名的成员（演示“Astra 反驳 Sol”）。
  final _CallPlan? call;
}

/// 演示：成员在回合里点名另一位成员交流 / 质疑 / 求助。
class _CallPlan {
  const _CallPlan({required this.target, required this.intent, required this.body});
  final String target;
  final CallIntent intent;
  final String body;

  bool get expectReply => intent != CallIntent.talk;
}

class _ToolScript {
  const _ToolScript(this.title, this.kind, {this.detail, this.reason});
  final String title;
  final ToolKind kind;
  final String? detail;
  final String? reason;
}

class _Script {
  const _Script({required this.activity, required this.thought, required this.tools, required this.body});
  final String activity;
  final String thought;
  final List<_ToolScript> tools;
  final String Function({bool rejected, bool ranCommand}) body;
}

class _RelayRun {
  bool paused = false;
  bool stopped = false;
  Completer<void>? _resume;

  Future<void> waitResume() {
    _resume ??= Completer<void>();
    return _resume!.future;
  }

  void release() {
    final c = _resume;
    _resume = null;
    if (c != null && !c.isCompleted) c.complete();
  }
}
