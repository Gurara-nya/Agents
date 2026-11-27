import 'dart:async';
import 'dart:math';

import '../core/format.dart';
import 'backend.dart';
import 'events.dart';
import 'mock_seed.dart';
import 'models.dart';

/// 本地模拟的群服务：不连主机也能完整演示流式回复、工具调用、原生权限请求、
/// 接力交接、暂停 / 取消和排队。行为尽量贴近 DESIGN.md 的调度规则。
class MockBackend implements RoomBackend {
  MockBackend() {
    final seed = Seed();
    for (final m in seed.members()) {
      _members[m.id] = m;
    }
    _projects = seed.projects();
    for (final p in _projects) {
      for (final r in p.rooms) {
        _rooms[r.id] = r;
        _projectPath[r.id] = p.path;
      }
    }
    _messages.addAll(seed.messages());
    _tasks['r-retry'] = seed.retryTask();
    _artifacts['r-retry'] = seed.retryArtifacts();
    _approvals['r-retry'] = [seed.seedApproval()];
  }

  final _events = StreamController<BackendEvent>.broadcast();
  final _rng = Random();
  final Map<String, Member> _members = {};
  late final List<Project> _projects;
  final Map<String, Room> _rooms = {};
  final Map<String, String> _projectPath = {};
  final Map<String, List<Message>> _messages = {};
  final Map<String, TaskInfo> _tasks = {};
  final Map<String, List<Artifact>> _artifacts = {};
  final Map<String, List<ApprovalRequest>> _approvals = {};
  final Map<String, Completer<String>> _approvalWaiters = {};
  final Map<String, Future<void>> _locks = {};
  final Map<String, int> _inflight = {};
  final Map<String, bool> _cancel = {};
  final Set<String> _alwaysAllow = {};
  final Map<String, _RelayRun> _relays = {};
  String? _activeRoom;
  bool _closed = false;
  Timer? _ambient;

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
    // 演示：过一会儿在另一个群里冒出一条新消息，展示未读提醒。
    _ambient = Timer(const Duration(seconds: 24), _ambientMessage);
    return const HostInfo(
      name: '演示主机',
      version: 'room-server 0.1.0（模拟）',
      runtimes: ['codex app-server 0.171.0-alpha.13.2', 'agy acp 1.5.18'],
    );
  }

  @override
  Future<void> close() async {
    _closed = true;
    _ambient?.cancel();
    _ambient = null;
    for (final w in _approvalWaiters.values) {
      if (!w.isCompleted) w.complete('reject_once');
    }
    _approvalWaiters.clear();
    if (!_events.isClosed) {
      unawaited(_events.close());
    }
  }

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
          Project(id: p.id, name: p.name, path: p.path, rooms: [for (final r in p.rooms) _rooms[r.id]!]),
      ];

  @override
  Future<RoomSnapshot> loadRoom(String roomId) async {
    await _sleep(220 + _rng.nextInt(160));
    final room = _rooms[roomId];
    if (room == null) throw BackendException('群不存在：$roomId', status: 404);
    return RoomSnapshot(
      room: room,
      messages: List.of(_messages[roomId] ?? const []),
      task: _tasks[roomId],
      artifacts: List.of(_artifacts[roomId] ?? const []),
      approvals: List.of(_approvals[roomId] ?? const []),
    );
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

  // -------------------------------------------------------------------------
  // 发言与调度
  // -------------------------------------------------------------------------

  @override
  Future<void> sendMessage(SendMessageRequest r) async {
    await _sleep(60);
    final wakes = r.mode != SendMode.group;
    final userMsg = Message(
      id: r.clientMessageId,
      roomId: r.roomId,
      authorId: userId,
      to: wakes ? (r.mode == SendMode.relay ? [r.recipients.first] : r.recipients) : const [],
      replyToId: r.replyToId,
      createdAt: DateTime.now(),
      body: r.body,
      deliveries: {
        if (wakes)
          for (final m in (r.mode == SendMode.relay ? [r.recipients.first] : r.recipients)) m: DeliveryState.queued,
      },
      meta: {'mode': r.mode.name},
    );
    _addMessage(userMsg);
    _touchRoom(r.roomId, '你：${_firstLine(r.body)}');

    switch (r.mode) {
      case SendMode.group:
        return;
      case SendMode.direct:
      case SendMode.fanout:
        for (var i = 0; i < r.recipients.length; i++) {
          final turn = _Turn(roomId: r.roomId, memberId: r.recipients[i], triggerId: userMsg.id, prompt: r.body);
          unawaited(_delayedTurn(Duration(milliseconds: 180 + i * 520), turn));
        }
      case SendMode.relay:
        unawaited(_runRelay(r, userMsg));
    }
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
        _addEvent(roomId, '继续接力', const {'type': 'relay.resume'});
      case RelayCommand.stop:
        if (task == null) return;
        if (run != null) {
          run.stopped = true;
          run.release();
        } else {
          final finished = task.status == RelayStatus.awaitingUser;
          _setTask(task.copyWith(status: finished ? RelayStatus.finished : RelayStatus.stopped, holderId: null));
          _addEvent(roomId, finished ? '你结束了这次接力任务' : '接力已停止', const {'type': 'relay.stop'});
        }
    }
  }

  @override
  Future<void> cancelTurn(String memberId) async {
    _cancel[memberId] = true;
    // 正在等审批的一轮：按取消处理所有挂起的权限请求。
    for (final entry in _approvals.entries) {
      for (final a in entry.value) {
        if (a.memberId == memberId && a.isPending) {
          await resolveApproval(a.id, 'reject_once');
        }
      }
    }
  }

  @override
  Future<void> resolveApproval(String approvalId, String optionId) async {
    for (final entry in _approvals.entries) {
      final list = entry.value;
      final i = list.indexWhere((a) => a.id == approvalId);
      if (i < 0) continue;
      final a = list[i];
      if (!a.isPending) return;
      list[i] = a.resolve(optionId);
      final option = a.options.firstWhere((o) => o.id == optionId, orElse: () => a.options.last);
      if (option.kind == PermissionKind.allowAlways) _alwaysAllow.add(a.memberId);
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

  // -------------------------------------------------------------------------
  // 接力
  // -------------------------------------------------------------------------

  Future<void> _runRelay(SendMessageRequest r, Message userMsg) async {
    final roomId = r.roomId;
    final order = r.recipients;
    final limit = r.handoffLimit ?? 8;
    final run = _RelayRun();
    _relays[roomId] = run;
    var task = TaskInfo(
      id: newId('task'),
      roomId: roomId,
      goal: _firstLine(r.body, max: 40),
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
          Handoff(from: mid, to: to, at: DateTime.now(), messageId: msgId, note: next == null ? '等你审阅' : '继续处理'),
        ],
      );
      _setTask(task);
      final n = task.handoffs;
      _addEvent(
        roomId,
        next == null
            ? '${_name(mid)} 把结果交回给你 · 交接 $n/$limit'
            : '${_name(mid)} 把接力交给 ${_name(next)} · 交接 $n/$limit',
        {'type': 'handoff', 'from': mid, 'to': to, 'n': n, 'limit': limit},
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
  // 一轮回合
  // -------------------------------------------------------------------------

  Future<void> _delayedTurn(Duration delay, _Turn t) async {
    await _sleep(delay.inMilliseconds);
    await _enqueueTurn(t);
  }

  /// 每位成员同时只执行一轮，忙时来信排队。
  Future<String?> _enqueueTurn(_Turn t) {
    final mid = t.memberId;
    final busy = (_inflight[mid] ?? 0) > 0;
    _inflight[mid] = (_inflight[mid] ?? 0) + 1;
    _patchDelivery(t.roomId, t.triggerId, mid, busy ? DeliveryState.queued : DeliveryState.delivered);
    if (busy) _setMember(mid, (m) => m.copyWith(queued: (_inflight[mid] ?? 1) - 1));

    final prev = _locks[mid] ?? Future<void>.value();
    final gate = Completer<void>();
    _locks[mid] = gate.future;
    return prev.then((_) => _performTurn(t)).whenComplete(() {
      _inflight[mid] = (_inflight[mid] ?? 1) - 1;
      _setMember(mid, (m) => m.copyWith(queued: max(0, (_inflight[mid] ?? 0) - 1)));
      gate.complete();
    });
  }

  Future<String?> _performTurn(_Turn t) async {
    if (_closed) return null;
    final roomId = t.roomId;
    final mid = t.memberId;
    final script = _script(mid, t);
    _cancel[mid] = false;
    bool cancelled() => _cancel[mid] == true || _closed;

    _patchDelivery(roomId, t.triggerId, mid, DeliveryState.working);
    _setMember(mid, (m) => m.copyWith(status: MemberStatus.thinking, activity: script.activity));

    final msgId = newId('m');
    _addMessage(Message(
      id: msgId,
      roomId: roomId,
      authorId: mid,
      to: t.replyTo ?? const [userId],
      replyToId: t.triggerId,
      createdAt: DateTime.now(),
      state: MessageState.streaming,
    ));

    final watch = Stopwatch()..start();
    for (final chunk in _chunks(script.thought, 5, 9)) {
      if (cancelled()) break;
      _emitDelta(roomId, msgId, thought: chunk);
      await _sleep(38 + _rng.nextInt(30));
    }
    await _sleep(260);
    _patch(roomId, msgId, thinkingSeconds: max(2, watch.elapsed.inSeconds + 3 + _rng.nextInt(8)));

    var rejected = false;
    var ranCommand = false;
    for (final tool in script.tools) {
      if (cancelled()) break;
      _setMember(mid, (m) => m.copyWith(status: MemberStatus.tool, activity: tool.title));
      var call = ToolCall(id: newId('t'), title: tool.title, kind: tool.kind, status: ToolStatus.running, detail: tool.detail);
      _patch(roomId, msgId, toolCall: call);
      if (tool.kind == ToolKind.execute && !_alwaysAllow.contains(mid)) {
        call = call.copyWith(status: ToolStatus.pending);
        _patch(roomId, msgId, toolCall: call);
        final optionId = await _requestApproval(roomId, mid, tool);
        final allowed = optionId.startsWith('allow');
        if (!allowed || cancelled()) {
          rejected = true;
          _patch(roomId, msgId, toolCall: call.copyWith(status: ToolStatus.failed, detail: '${tool.detail} · 已拒绝'));
          continue;
        }
        call = call.copyWith(status: ToolStatus.running);
        _patch(roomId, msgId, toolCall: call);
        _setMember(mid, (m) => m.copyWith(status: MemberStatus.tool, activity: tool.title));
        ranCommand = true;
      }
      await _sleep(650 + _rng.nextInt(700));
      if (cancelled()) break;
      _patch(roomId, msgId, toolCall: call.copyWith(status: ToolStatus.done));
    }

    if (!cancelled()) {
      _setMember(mid, (m) => m.copyWith(status: MemberStatus.streaming, activity: '正在回复'));
      final body = script.body(rejected: rejected, ranCommand: ranCommand);
      for (final chunk in _chunks(body, 2, 6)) {
        if (cancelled()) break;
        _emitDelta(roomId, msgId, text: chunk);
        await _sleep(18 + _rng.nextInt(26));
      }
    }

    final wasCancelled = cancelled();
    _patch(roomId, msgId, state: wasCancelled ? MessageState.cancelled : MessageState.done);
    _patchDelivery(roomId, t.triggerId, mid, wasCancelled ? DeliveryState.failed : DeliveryState.done);
    _setMember(mid, (m) => m.copyWith(status: MemberStatus.idle, activity: null, modelVerified: true));
    _cancel[mid] = false;
    if (wasCancelled) {
      _addEvent(roomId, '你取消了 ${_name(mid)} 的这一轮', const {'type': 'turn.cancel'});
      return null;
    }
    final finalBody = _find(roomId, msgId)?.body ?? '';
    _touchRoom(roomId, '${_name(mid)}：${_firstLine(finalBody)}', countUnread: true);
    return msgId;
  }

  Future<String> _requestApproval(String roomId, String memberId, _ToolScript tool) {
    final a = ApprovalRequest(
      id: newId('ap'),
      roomId: roomId,
      memberId: memberId,
      action: '执行命令',
      detail: tool.detail ?? tool.title,
      cwd: _projectPath[roomId],
      reason: tool.reason,
      createdAt: DateTime.now(),
      options: Seed.standardOptions(),
    );
    (_approvals[roomId] ??= []).add(a);
    _setMember(memberId, (m) => m.copyWith(status: MemberStatus.awaitingApproval, activity: '等待批准：${a.detail}'));
    final c = Completer<String>();
    _approvalWaiters[a.id] = c;
    _emit(ApprovalRequested(a));
    return c.future;
  }

  /// 种子数据里 Sol 的 pytest 请求被处理后的后续。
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
      _patch(roomId, 'm5', toolCall: call.copyWith(status: ToolStatus.failed, detail: 'pytest -q tests/test_retry.py · 已拒绝'));
      _setMember('sol', (m) => m.copyWith(status: MemberStatus.idle, activity: null));
      await _sleep(500);
      await _postScripted(roomId, 'sol', 'm5', '好的，测试先不运行。你可以在本机手动执行 `pytest -q tests/test_retry.py`，结果贴回群里我来核对。');
      return;
    }
    _setMember('sol', (m) => m.copyWith(status: MemberStatus.tool, activity: '运行测试'));
    _patch(roomId, 'm5', toolCall: call);
    await _sleep(1600);
    _patch(roomId, 'm5', toolCall: call.copyWith(status: ToolStatus.done, detail: 'pytest -q tests/test_retry.py · 2 passed'));
    _setMember('sol', (m) => m.copyWith(status: MemberStatus.idle, activity: null));
    final task = _tasks[roomId];
    if (task != null) {
      _setTask(task.copyWith(criteria: [for (final c in task.criteria) Criterion(c.text, done: true)]));
    }
    await _postScripted(
      roomId,
      'sol',
      'm5',
      '测试通过：`2 passed in 0.41s`。\n\n'
          '- 写入前断网：重发 1 次，服务端 1 条记录 ✓\n'
          '- 写入后丢回执：查询 1 次，没有重发 ✓\n\n'
          '三个完成条件都满足了，请你决定是否合并。',
    );
  }

  Future<void> _postScripted(String roomId, String mid, String replyTo, String body) async {
    final id = newId('m');
    _setMember(mid, (m) => m.copyWith(status: MemberStatus.streaming, activity: '正在回复'));
    _addMessage(Message(
      id: id,
      roomId: roomId,
      authorId: mid,
      to: const [userId],
      replyToId: replyTo,
      createdAt: DateTime.now(),
      state: MessageState.streaming,
      thinkingSeconds: 2,
    ));
    for (final chunk in _chunks(body, 2, 6)) {
      _emitDelta(roomId, id, text: chunk);
      await _sleep(20 + _rng.nextInt(24));
    }
    _patch(roomId, id, state: MessageState.done);
    _setMember(mid, (m) => m.copyWith(status: MemberStatus.idle, activity: null));
    _touchRoom(roomId, '${_name(mid)}：${_firstLine(body)}', countUnread: true);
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
    final tail = t.next != null ? '请 ${_name(t.next!)} 接着处理。' : '以上，请你看一下。';
    switch (mid) {
      case 'astra':
        return _Script(
          activity: '拟定方案',
          thought: '先确认目标和约束：$p。拆成能独立验证的小步骤，先给最小可行方案，再请其他成员从各自角度挑战。',
          tools: const [
            _ToolScript('读取 src/sync/retry.py', ToolKind.read),
            _ToolScript('搜索相关调用', ToolKind.search, detail: 'send_with_retry · 3 处'),
          ],
          body: ({rejected = false, ranCommand = false}) => '收到：「$p」。我先给出一个最小可行方案：\n\n'
              '1. 把目标拆成三个可以单独验证的步骤\n'
              '2. 每次对外写入都带上请求编号 `request_id`，保证可以安全重试\n'
              '3. 每一步都留下可复核的产物（补丁或测试）\n\n'
              '$tail',
        );
      case 'carbon':
        return _Script(
          activity: '复核异常路径',
          thought: '从断网、超时、重复投递三个角度看「$p」。重点是“已经写入但回执丢失”，这时盲目重发会重复写入。',
          tools: const [
            _ToolScript('读取 src/sync/transport.py', ToolKind.read),
            _ToolScript('运行断网模拟', ToolKind.execute,
                detail: 'python -m sync.sim --drop-ack --rounds 50', reason: '验证回执丢失时是否会重复写入'),
          ],
          body: ({rejected = false, ranCommand = false}) => '我从异常路径复核了「$p」：\n\n'
              '- **风险**：回执丢失时重发，会导致重复写入\n'
              '- **建议**：请求编号和写入结果一起持久化，重连后先查这个编号\n'
              '- **边界**：`TimeoutError` 和 `ConnectionError` 分开记录\n\n'
              '```python\n'
              'existing = await client.lookup(request_id)\n'
              'if existing is not None:\n'
              '    return existing\n'
              '```\n\n'
              '${rejected ? '模拟命令被拒绝，以上结论来自静态阅读。\n\n' : ranCommand ? '模拟 50 轮，修正后没有出现重复写入。\n\n' : ''}'
              '$tail',
        );
      case 'sol':
        return _Script(
          activity: '整理测试',
          thought: '把前面的讨论落成可执行的检查项，每个场景写清前置条件和预期结果。',
          tools: const [
            _ToolScript('更新 tests/test_retry.py', ToolKind.edit, detail: '+12'),
            _ToolScript('运行测试', ToolKind.execute, detail: 'pytest -q tests/test_retry.py', reason: '运行新增的检查项'),
          ],
          body: ({rejected = false, ranCommand = false}) => '我把「$p」整理成可执行的检查项：\n\n'
              '- [x] 写入前断网：只重发一次，服务端 1 条记录\n'
              '- [x] 写入后丢回执：重连先查编号，不再重发\n'
              '- [ ] 连续超时：退避上限 30 秒（待补）\n\n'
              '${rejected ? '测试未运行：命令被拒绝。\n\n' : ranCommand ? '测试结果：`3 passed in 0.52s`\n\n' : ''}'
              '$tail',
        );
    }
    return _Script(
      activity: '处理中',
      thought: '阅读上下文，整理回复。',
      tools: const [],
      body: ({rejected = false, ranCommand = false}) => '收到：「$p」。\n\n$tail',
    );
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
    _replace(roomId, m.copyWith(body: m.body + text, thoughts: m.thoughts + thought));
    _emit(MessageDelta(roomId: roomId, messageId: id, text: text, thought: thought));
  }

  void _patch(String roomId, String id, {MessageState? state, int? thinkingSeconds, ToolCall? toolCall}) {
    final m = _find(roomId, id);
    if (m == null) return;
    var tools = m.toolCalls;
    if (toolCall != null) {
      final i = tools.indexWhere((x) => x.id == toolCall.id);
      tools = i < 0 ? [...tools, toolCall] : [for (final x in tools) x.id == toolCall.id ? toolCall : x];
    }
    _replace(
      roomId,
      m.copyWith(state: state, thinkingSeconds: thinkingSeconds ?? m.thinkingSeconds, toolCalls: tools),
    );
    _emit(MessagePatched(roomId: roomId, messageId: id, state: state, thinkingSeconds: thinkingSeconds, toolCall: toolCall));
  }

  void _patchDelivery(String roomId, String messageId, String memberId, DeliveryState s) {
    final m = _find(roomId, messageId);
    if (m == null) return;
    final d = {...m.deliveries, memberId: s};
    _replace(roomId, m.copyWith(deliveries: d));
    _emit(MessagePatched(roomId: roomId, messageId: messageId, deliveries: {memberId: s}));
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

  String _name(String id) => id == userId ? '你' : (_members[id]?.name ?? id);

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
  });
  final String roomId;
  final String memberId;
  final String triggerId;
  final String prompt;
  final List<String>? replyTo;
  final String? next;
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
