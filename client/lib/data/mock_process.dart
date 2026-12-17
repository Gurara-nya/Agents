import 'dart:async';

import '../state/process_parse.dart';
import 'backend.dart';
import 'models.dart';

/// 过程有变化时通知（对应宿主的 turn.process.updated）。
typedef ProcessNotify = void Function(
  String roomId,
  String turnKey,
  String memberId,
  String state,
  int revision,
  String? group,
  String? stepId,
  ProcessSummary summary,
);

class _Step {
  _Step({
    required this.id,
    required this.group,
    required this.kind,
    required this.title,
    required this.status,
    required this.startedAt,
    this.parentId,
    Json? attributes,
  })  : updatedAt = startedAt,
        attributes = {...?attributes};

  final String id;
  final String group;
  final String kind;
  String title;
  StepStatus status;
  final String? parentId;
  final DateTime startedAt;
  DateTime? finishedAt;
  DateTime updatedAt;
  final Json attributes;
  final StringBuffer text = StringBuffer();
  int generation = 0;

  String? _preview(String raw) {
    if (raw.isEmpty) return null;
    final runes = raw.runes.toList();
    if (kind == 'plan' || group == 'approvals' || runes.length <= 600) return raw;
    if (kind == 'narration' || kind == 'summary' || kind == 'toolProgress' || group == 'changes') {
      return '${String.fromCharCodes(runes.take(600))}…';
    }
    return '…${String.fromCharCodes(runes.skip(runes.length - 400))}';
  }

  ProcessStep toStep({String? fileFormat}) {
    final raw = text.toString();
    final attrs = {...attributes};
    if (fileFormat == 'structured' && group == 'changes' && raw.isNotEmpty && attrs['files'] is! List) {
      final parsed = parseDiffFiles(raw);
      if (parsed.isNotEmpty) {
        attrs['files'] = [
          for (final f in parsed)
            {
              'path': f.path,
              if (f.oldPath != null) 'oldPath': f.oldPath,
              'kind': f.kind.name,
              'additions': f.additions,
              'deletions': f.deletions,
              if (f.patch.isNotEmpty) 'patch': f.patch,
            },
        ];
      }
    }
    return ProcessStep(
      id: id,
      group: group,
      kind: kind,
      title: title,
      status: status,
      parentId: parentId,
      startedAt: startedAt,
      finishedAt: finishedAt,
      updatedAt: updatedAt,
      durationMs: finishedAt?.difference(startedAt).inMilliseconds,
      attributes: Map.unmodifiable(attrs),
      hasDetail: raw.isNotEmpty || attrs.isNotEmpty,
      hasText: raw.isNotEmpty,
      detailAvailability: raw.isNotEmpty ? 'text' : (attrs.isNotEmpty ? 'metadataOnly' : 'none'),
      detailLength: raw.runes.length,
      preview: _preview(raw),
    );
  }
}

class _Run {
  _Run({
    required this.roomId,
    required this.turnKey,
    required this.memberId,
    required this.sourceId,
    this.projectId,
    this.sourceAuthorId,
    this.targetMemberIds = const [],
    required this.vendor,
    required this.model,
    required this.workspace,
    required this.startedAt,
    this.settings,
  });

  final String roomId;
  final String turnKey;
  final String memberId;
  final String? sourceId;
  final String? projectId;
  final String? sourceAuthorId;
  List<String> targetMemberIds;
  final String vendor;
  final String model;
  final Json workspace;
  final Json? settings;
  DateTime startedAt;
  DateTime? finishedAt;
  String state = 'preparing';
  int revision = 0;
  final List<_Step> steps = [];
  ProcessView view = const ProcessView();
}

/// 演示后端的过程记录：分组、步骤 ID、状态、折叠偏好、0.7 摘要/文件证据与正文代数均与宿主一致。
class MockProcessStore {
  MockProcessStore(this._notify);

  final ProcessNotify _notify;
  final Map<String, _Run> _runs = {};
  final Map<String, Timer> _coalesce = {};

  List<UsageGroup> usageGroups([String? roomId]) => [
    for (final run in _runs.values)
      if (roomId == null || roomId.isEmpty || run.roomId == roomId) _usageOf(run),
  ];

  UsageGroup _usageOf(_Run run) {
    final latest = run.steps.where((s) => s.kind == 'tokens').lastOrNull?.attributes;
    final measured = latest != null && ['totalTokens', 'inputTokens', 'outputTokens'].any((k) => latest[k] is int);
    return UsageGroup.fromJson({
      ...?latest,
      'roomId': run.roomId,
      'memberId': run.memberId,
      'model': run.model,
      'day': run.startedAt.toIso8601String().substring(0, 10),
      'turns': 1,
      'measuredTurns': measured ? 1 : 0,
      'durationMs': run.finishedAt?.difference(run.startedAt).inMilliseconds ?? 0,
    });
  }

  int? roomTokens(String roomId) {
    final groups = usageGroups(roomId);
    if (!groups.any((group) => group.measuredTurns > 0)) return null;
    return UsageReport(groups: groups).totalTokens;
  }
  bool has(String turnKey) => _runs.containsKey(turnKey);
  String? sourceIdOf(String turnKey) => _runs[turnKey]?.sourceId;

  static String stepId(String kind, String source) => 'step_${kind}_$source';

  void begin({
    required String roomId,
    required String turnKey,
    required String memberId,
    required String vendor,
    required String model,
    required String cwd,
    String? projectId,
    String? sourceId,
    String? sourceAuthorId,
    List<String> targetMemberIds = const [],
    Json? settings,
    DateTime? at,
  }) {
    final now = at ?? DateTime.now();
    _runs[turnKey] = _Run(
      roomId: roomId,
      turnKey: turnKey,
      memberId: memberId,
      projectId: projectId,
      sourceId: sourceId,
      sourceAuthorId: sourceAuthorId,
      targetMemberIds: List.of(targetMemberIds),
      vendor: vendor,
      model: model,
      settings: settings,
      workspace: {'configuredCwd': cwd, 'displayCwd': cwd, 'displaySource': 'configuration', 'relativePath': ''},
      startedAt: now,
    );
    step(turnKey, group: 'run', kind: 'setup', source: 'setup-1', title: '准备原生会话', status: StepStatus.running, at: now,
        attributes: {'configuredCwd': cwd, 'vendor': vendor, 'model': model});
  }

  void ready(String turnKey, {DateTime? at}) {
    final run = _runs[turnKey];
    if (run == null) return;
    final now = at ?? DateTime.now();
    run.state = 'running';
    step(turnKey, group: 'run', kind: 'setup', source: 'setup-1', title: '原生会话就绪', status: StepStatus.done, at: now,
        attributes: {'processCwd': run.workspace['configuredCwd'], 'evidence': 'process'});
    step(turnKey, group: 'run', kind: 'execution', source: 'execute-1', title: '模型正在处理', status: StepStatus.running, at: now);
  }

  /// 新增或更新一个步骤；append 为真时把 text 追加到已有正文（流式输出）；非追加覆盖时递增 textGeneration。
  String step(
    String turnKey, {
    required String group,
    required String kind,
    required String source,
    String? title,
    StepStatus? status,
    String? text,
    bool append = false,
    Json? attributes,
    String? parentId,
    DateTime? at,
  }) {
    final id = stepId(kind, source);
    final run = _runs[turnKey];
    if (run == null) return id;
    final now = at ?? DateTime.now();
    var s = run.steps.where((x) => x.id == id).firstOrNull;
    final isNew = s == null;
    if (s == null) {
      s = _Step(
        id: id,
        group: group,
        kind: kind,
        title: title ?? kind,
        status: status ?? StepStatus.running,
        startedAt: now,
        parentId: parentId,
        attributes: attributes,
      );
      run.steps.add(s);
    } else {
      if (title != null) s.title = title;
      if (status != null && !(s.status.isLive == false && status.isLive)) s.status = status;
      if (attributes != null) s.attributes.addAll(attributes);
    }
    if (!s.status.isLive) s.finishedAt ??= now;
    s.updatedAt = now;
    if (text != null) {
      if (!append) {
        if (s.text.isNotEmpty) s.generation++;
        s.text.clear();
      }
      s.text.write(text);
    }
    run.revision++;
    _changed(run, group, id, coalesce: append && !isNew && s.status.isLive);
    return id;
  }

  void finish(String turnKey, String state, {DateTime? at}) {
    final run = _runs[turnKey];
    if (run == null) return;
    final now = at ?? DateTime.now();
    final terminal = switch (state) {
      'done' => StepStatus.done,
      'cancelled' => StepStatus.cancelled,
      'failed' => StepStatus.failed,
      _ => StepStatus.uncertain,
    };
    step(turnKey, group: 'run', kind: 'execution', source: 'execute-1', title: '模型回合结束', status: terminal, at: now);
    for (final s in run.steps) {
      if (s.status.isLive) {
        s.status = terminal == StepStatus.done && (s.group == 'tools' || s.group == 'approvals') ? StepStatus.uncertain : terminal;
        s.finishedAt = now;
        s.updatedAt = now;
      }
    }
    run.state = state;
    run.finishedAt = now;
    run.revision++;
    _changed(run, null, null);
  }

  void setView(String turnKey, ProcessView view) => _runs[turnKey]?.view = view;

  void _changed(_Run run, String? group, String? stepId, {bool coalesce = false}) {
    void fire() => _notify(
          run.roomId,
          run.turnKey,
          run.memberId,
          run.state,
          run.revision,
          group,
          stepId,
          summaryOf(run.turnKey),
        );
    if (!coalesce) {
      _coalesce.remove(run.turnKey)?.cancel();
      fire();
      return;
    }
    _coalesce[run.turnKey] ??= Timer(const Duration(milliseconds: 180), () {
      _coalesce.remove(run.turnKey);
      fire();
    });
  }

  void dispose() {
    for (final t in _coalesce.values) {
      t.cancel();
    }
    _coalesce.clear();
  }

  // -------------------------------------------------------------------------
  // 0.7 摘要与去重文件证据
  // -------------------------------------------------------------------------

  ProcessSummary summaryOf(String turnKey) {
    final run = _runs[turnKey];
    if (run == null) return const ProcessSummary(availability: 'none');
    final allSteps = [for (final s in run.steps) s.toStep()];
    final textMap = {for (final s in run.steps) s.id: s.text.toString()};
    final files = filesOf(allSteps, (id) => textMap[id]);
    var tools = 0, toolsFailed = 0, approvalsPending = 0, changes = 0, commands = 0;
    final usage = <String, Object?>{};
    ProcessStep? cur;
    String? latestNar;
    final timeline = <ProcessStep>[];
    for (final s in allSteps) {
      if (s.group == 'tools') {
        tools++;
        if (s.status.isBad) toolsFailed++;
        if (actionOf(s)?.isCommand == true) commands++;
      } else if (s.group == 'approvals' && s.status.isLive) {
        approvalsPending++;
      } else if (s.group == 'changes') {
        changes++;
      } else if (s.group == 'usage') {
        usage.addAll(s.attributes);
      }
      if (s.status.isLive && s.group != 'run' && s.group != 'usage') {
        if (cur == null || s.group == 'approvals' || (s.group == 'tools' && cur.group != 'approvals')) cur = s;
      }
      if ((s.kind == 'narration' || s.kind == 'summary') && (s.preview?.trim().isNotEmpty ?? false)) {
        latestNar = s.preview!.trim();
      }
      if (s.group != 'usage' &&
          s.kind != 'activity' &&
          (s.group != 'run' || s.status.isBad || s.kind == 'modelChange' || s.kind == 'compaction')) {
        timeline.add(s);
      }
    }
    ProcessRecentStep toRecent(ProcessStep s) => ProcessRecentStep(
          stepId: s.id,
          group: s.group,
          kind: s.kind,
          title: s.title,
          status: s.status,
          at: s.startedAt,
          updatedAt: s.updatedAt,
          preview: s.preview,
          toolKind: s.attributes['toolKind'] as String?,
          server: s.attributes['server'] as String?,
          tool: (s.attributes['tool'] ?? s.attributes['toolName']) as String?,
          detail: (s.attributes['inputSummary'] ?? s.attributes['command']) as String?,
        );
    final tail = timeline.length <= 4 ? timeline : timeline.sublist(timeline.length - 4);
    final changedCount = files.where((f) => f.changed).length;
    final readCount = files.where((f) => !f.changed).length;
    final phase = _phaseOf(run, cur, allSteps);
    return ProcessSummary(
      state: run.state,
      revision: run.revision,
      availability: 'recorded',
      startedAt: run.startedAt,
      finishedAt: run.finishedAt,
      durationMs: run.finishedAt?.difference(run.startedAt).inMilliseconds,
      counts: ProcessActivityCounts(
        tools: tools,
        toolsFailed: toolsFailed,
        approvalsPending: approvalsPending,
        changes: changes,
        steps: allSteps.length,
        commands: commands,
        filesRead: readCount,
        filesChanged: changedCount,
      ),
      current: cur == null ? null : toRecent(cur),
      latestNarration: latestNar,
      recentSteps: [for (final s in tail) toRecent(s)],
      usage: Map.unmodifiable(usage),
      sourceAuthorId: run.sourceAuthorId,
      targetMemberIds: List.unmodifiable(run.targetMemberIds),
      phase: phase,
    );
  }

  TurnPhase _phaseOf(_Run run, ProcessStep? cur, List<ProcessStep> allSteps) {
    final from = run.sourceAuthorId;
    final to = run.targetMemberIds;
    if (run.state == 'cancelled') {
      return TurnPhase(code: 'cancelled', label: '已停止', actorId: run.memberId, fromMemberId: from, toMemberIds: to);
    }
    if (run.state == 'failed') {
      return TurnPhase(code: 'failed', label: '失败', actorId: run.memberId, fromMemberId: from, toMemberIds: to);
    }
    if (run.state == 'uncertain') {
      return TurnPhase(code: 'uncertain', label: '待核对', actorId: run.memberId, fromMemberId: from, toMemberIds: to);
    }
    if (cur != null) {
      if (cur.group == 'approvals') {
        return TurnPhase(
          code: 'awaiting_approval',
          label: '待审批',
          actorId: run.memberId,
          fromMemberId: from,
          toMemberIds: to,
          detail: cur.preview,
        );
      }
      final tool = (cur.attributes['tool'] ?? cur.attributes['toolName']) as String?;
      final tk = cur.attributes['toolKind'] as String?;
      if (tool == 'minutes_append') {
        return TurnPhase(code: 'writing_minutes', label: '撰写纪要中', actorId: run.memberId, fromMemberId: from, toMemberIds: to, target: tool);
      }
      if (tool == 'board_upsert_item' || tool == 'board_set_focus') {
        return TurnPhase(code: 'updating_board', label: '更新面板中', actorId: run.memberId, fromMemberId: from, toMemberIds: to, target: tool);
      }
      if (tool == 'artifact_publish') {
        return TurnPhase(code: 'publishing_artifact', label: '发布产物中', actorId: run.memberId, fromMemberId: from, toMemberIds: to, target: tool);
      }
      if (tool == 'send_message') {
        return TurnPhase(code: 'handing_off', label: '交付中', actorId: run.memberId, fromMemberId: from, toMemberIds: to, target: tool);
      }
      if (tk == 'execute' || cur.attributes['command'] is String) {
        return TurnPhase(code: 'running_command', label: '执行命令中', actorId: run.memberId, fromMemberId: from, toMemberIds: to, detail: cur.title);
      }
      if (tk == 'edit' || tk == 'delete' || tk == 'move') {
        return TurnPhase(code: 'editing_files', label: '编辑文件中', actorId: run.memberId, fromMemberId: from, toMemberIds: to, detail: cur.title);
      }
      if (tk == 'search') {
        return TurnPhase(code: 'searching', label: '检索代码中', actorId: run.memberId, fromMemberId: from, toMemberIds: to, detail: cur.title);
      }
      if (tk == 'read') {
        return TurnPhase(code: 'reading_files', label: '查阅文件中', actorId: run.memberId, fromMemberId: from, toMemberIds: to, detail: cur.title);
      }
    }
    if (run.state == 'done') {
      return TurnPhase(
        code: to.isNotEmpty ? 'delivered' : 'done',
        label: '完成',
        actorId: run.memberId,
        fromMemberId: from,
        toMemberIds: to,
      );
    }
    if (run.state == 'preparing') {
      return TurnPhase(code: 'received_task', label: '已收到任务', actorId: run.memberId, fromMemberId: from, toMemberIds: to);
    }
    final hasNarration = allSteps.any((s) => s.kind == 'narration' || s.kind == 'summary');
    return TurnPhase(
      code: hasNarration ? 'thinking' : 'received_task',
      label: hasNarration ? '思考分析中' : '已收到任务',
      actorId: run.memberId,
      fromMemberId: from,
      toMemberIds: to,
    );
  }

  List<(TurnFileEvidence, String)> _buildTurnFiles(_Run run) {
    final allSteps = [for (final s in run.steps) s.toStep(fileFormat: 'structured')];
    final textMap = {for (final s in run.steps) s.id: s.text.toString()};
    final touches = filesOf(allSteps, (id) => textMap[id]);
    final out = <(TurnFileEvidence, String)>[];
    for (var i = 0; i < touches.length; i++) {
      final f = touches[i];
      final patch = f.patches.join('\n');
      final fid = 'tf_${i}_${f.path.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')}';
      out.add((
        TurnFileEvidence(
          id: fid,
          path: f.path,
          oldPath: f.oldPath,
          operations: [for (final o in f.ops) o.name],
          stepIds: List.unmodifiable(f.stepIds.toSet()),
          changed: f.changed,
          proposed: false,
          basis: f.changed ? 'diff' : 'tool',
          additions: f.changed ? f.additions : null,
          deletions: f.changed ? f.deletions : null,
          statsComplete: true,
          patchVersion: run.revision,
          patchLength: patch.runes.length,
          projectId: run.projectId,
          projectPath: f.path,
          exists: true,
        ),
        patch,
      ));
    }
    return out;
  }

  TurnFilesPage filesOfTurn(String turnKey, {int offset = 0, int limit = 50}) {
    final run = _runs[turnKey];
    if (run == null) return const TurnFilesPage();
    final built = _buildTurnFiles(run);
    final items = [for (final e in built) e.$1];
    final page = items.skip(offset).take(limit).toList();
    return TurnFilesPage(
      items: page,
      changedCount: items.where((x) => x.changed && !x.proposed).length,
      readCount: items.where((x) => !x.changed && !x.proposed).length,
      proposedCount: items.where((x) => x.proposed).length,
      total: items.length,
      offset: offset,
      nextOffset: offset + limit < items.length ? offset + limit : null,
    );
  }

  TurnFilePatchPage? filePatch(String turnKey, String fileId, {int offset = 0, int limit = 4096, int? version}) {
    final run = _runs[turnKey];
    if (run == null) return null;
    final built = _buildTurnFiles(run);
    final found = built.where((e) => e.$1.id == fileId).firstOrNull;
    if (found == null) return null;
    final (file, patch) = found;
    if (version != null && version != file.patchVersion) {
      throw const BackendException('文件差异已更新，请重新拉取文件清单', status: 409, code: 'turn_file_changed');
    }
    final runes = patch.runes.toList();
    final start = offset.clamp(0, runes.length);
    final end = (start + limit).clamp(0, runes.length);
    return TurnFilePatchPage(
      file: file,
      text: String.fromCharCodes(runes.sublist(start, end)),
      offset: start,
      endOffset: end,
      total: runes.length,
      nextOffset: end < runes.length ? end : null,
    );
  }

  // -------------------------------------------------------------------------
  // 查询接口（形状与宿主 REST 一致）
  // -------------------------------------------------------------------------

  ProcessPanel panel(String roomId, String turnKey, {SourceMessageBrief? sourceMessage}) {
    final run = _runs[turnKey];
    if (run == null) {
      return ProcessPanel(run: ProcessRun(turnKey: turnKey, roomId: roomId, availability: 'none'));
    }
    final groups = <ProcessGroup>[];
    for (final g in ProcessGroups.order) {
      final steps = run.steps.where((s) => s.group == g).toList();
      if (steps.isEmpty) continue;
      final states = <String, int>{};
      for (final s in steps) {
        states[s.status.name] = (states[s.status.name] ?? 0) + 1;
      }
      groups.add(ProcessGroup(
        id: g,
        title: ProcessGroups.title(g),
        count: steps.length,
        states: states,
        collapsed: run.view.groups[g] ?? true,
      ));
    }
    return ProcessPanel(
      run: ProcessRun(
        turnKey: turnKey,
        roomId: run.roomId,
        memberId: run.memberId,
        origin: 'message',
        sourceId: run.sourceId,
        state: run.state,
        vendor: run.vendor,
        model: run.model,
        workspace: run.workspace,
        startedAt: run.startedAt,
        finishedAt: run.finishedAt,
        durationMs: run.finishedAt?.difference(run.startedAt).inMilliseconds,
        attempt: 1,
        revision: run.revision,
        agentSettings: run.settings,
      ),
      groups: groups,
      view: run.view,
      summary: summaryOf(turnKey),
      sourceMessageIds: run.sourceId == null ? const [] : [run.sourceId!],
      sourceMessage: sourceMessage,
    );
  }

  ProcessStepPage steps(String turnKey, {String? group, int offset = 0, int limit = 200, String? fileFormat}) {
    final run = _runs[turnKey];
    final all = [
      for (final s in run?.steps ?? const <_Step>[])
        if (group == null || s.group == group) s.toStep(fileFormat: fileFormat),
    ];
    final page = all.skip(offset).take(limit).toList();
    return ProcessStepPage(
      items: page,
      total: all.length,
      offset: offset,
      nextOffset: offset + limit < all.length ? offset + limit : null,
    );
  }

  ProcessDetail? detail(String turnKey, String stepId, {int offset = 0, int limit = 4096, int? generation, int? tail}) {
    final s = _runs[turnKey]?.steps.where((x) => x.id == stepId).firstOrNull;
    if (s == null) return null;
    if (generation != null && generation != s.generation) {
      throw BackendException(
        '步骤正文已被重写，请从头重新读取',
        status: 409,
        code: 'step_text_changed',
        details: {'textGeneration': s.generation},
      );
    }
    final runes = s.text.toString().runes.toList();
    final int start;
    final int end;
    if (tail != null && tail > 0) {
      end = runes.length;
      start = (end - tail).clamp(0, end);
    } else {
      start = offset.clamp(0, runes.length);
      end = (start + limit).clamp(0, runes.length);
    }
    return ProcessDetail(
      step: s.toStep(),
      text: String.fromCharCodes(runes.sublist(start, end)),
      offset: start,
      endOffset: end,
      total: runes.length,
      nextOffset: end < runes.length ? end : null,
      textGeneration: s.generation,
    );
  }

  ProcessView patchView(String turnKey, Json patch) {
    final run = _runs[turnKey];
    if (run == null) return const ProcessView();
    run.view = patch['reset'] == true ? const ProcessView() : run.view.merge(patch);
    return run.view;
  }
}
