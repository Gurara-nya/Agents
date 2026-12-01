import '../../data/models.dart';

/// 回合流程里一条连线的来历。
enum UpstreamKind {
  /// 回复了本轮里另一条成员消息（接力 / 讨论 / 成员互发）。
  reply,

  /// 指挥者按运行计划的依赖派单（同一轮迭代内）。
  dispatch,

  /// 循环任务进入下一轮迭代：接上一轮迭代的收尾任务。
  iteration,

  /// 成员在自己的回合里主动发出的消息，接到所在回合。
  post,

  /// 没有计划数据时按时间推断：派单前最后完成的那条回复。
  timeline,

  /// 直接来自你的发言。
  root,

  /// 讨论协议：质询者针对被质询者的上一条发言（[UpstreamLink.note] 是争点数与严重度）。
  challenge,

  /// 讨论协议：答辩回应对方的质询（[UpstreamLink.note] 是让步 / 坚持 / 修正）。
  answer,

  /// 讨论协议：主持人汇总各方最后一条发言做裁决。
  verdict,

  /// 讨论协议：本阶段没有质询或答辩时，接着自己上一条发言。
  stance,

  /// 成员点名：被点名者的回复接到发起者的回合（[UpstreamLink.note] 是交流 / 质疑 / 求助）。
  call,

  /// 点名的回应交回发起者、唤醒 TA 跟进（[UpstreamLink.note] 是回复 / 回应 / 答复）。
  callback,
}

/// 一条回复的上游：[parent] 是本轮另一条回复的 ID，或 [RoundUpstream.root]（你的发言）。
class UpstreamLink {
  const UpstreamLink(this.parent, this.kind, {this.iteration, this.note});
  final String parent;
  final UpstreamKind kind;

  /// [UpstreamKind.iteration] 时为进入的迭代轮次。
  final int? iteration;

  /// 连线上的说明（讨论协议的质询 / 答辩）。
  final String? note;

  @override
  String toString() =>
      'UpstreamLink($parent, ${kind.name}${iteration == null ? '' : ', $iteration'}${note == null ? '' : ', $note'})';
}

/// 回复对应的运行任务（指挥轮次）。
class RoundTaskRef {
  const RoundTaskRef({required this.taskId, required this.title, required this.iteration});
  final String taskId;
  final String title;
  final int iteration;
}

/// 推断回合里每条成员回复“由谁引出”。
///
/// 宿主只把“触发这个回合的消息”记在 `replyToId` 上：接力 / 讨论里它就是上一位成员的回复，
/// 但指挥运行中触发消息是系统派单事件，单看 `replyToId` 会让所有回复都挂在你的发言下面。
/// 因此按以下顺序确定上游：
/// 1. `replyToId` 指向本轮另一条成员回复 → 就是它；
/// 2. 能对上运行任务（`turnKey`）→ 按计划依赖：同一轮迭代里所依赖任务的回复；
///    循环入口任务接上一轮迭代的收尾任务；首个任务接你的发言；
/// 3. 由系统事件（派单）触发但没有计划数据 → 按时间：派单前最后完成的那条回复；
/// 4. 成员在自己回合里主动发出、没有 `replyToId` 的消息 → 接到同一成员最近开始的回合；
/// 5. 其余 → 你的发言。
///
/// 讨论协议（回复带 `meta.debate`）优先：立论接你的问题；质询从被质询者的上一条发言连向质询者；
/// 答辩从对应的质询连向答辩者；裁决汇总各方最后一条发言。这样交叉质询在图上一眼可见，而不是一条直线。
class RoundUpstream {
  RoundUpstream._(this.links, this.tasks);

  static const root = 'root';

  /// 回复 ID → 上游连线（至少一条）。
  final Map<String, List<UpstreamLink>> links;

  /// 回复 ID → 对应的运行任务（仅指挥轮次）。
  final Map<String, RoundTaskRef> tasks;

  static RoundUpstream resolve({
    required List<Message> replies,
    required List<Message> events,
    required String? rootId,
    OrchestratorRun? run,

    /// 已并入回合卡片的消息（同回合 send_message 发出的）映射回回合回复的 ID。
    String Function(String id)? canonical,

    /// 按 ID 取原始消息（含已并入回合卡片的点名消息），用来认出成员之间的点名往来。
    Message? Function(String id)? lookup,
  }) {
    String canon(String id) => canonical == null ? id : canonical(id);
    final replyIds = {for (final m in replies) m.id};
    final eventsById = {for (final e in events) e.id: e};
    final replyByTurnKey = {for (final m in replies) m.processRef?.turnKey ?? m.id: m.id};

    // 运行任务：turnKey → (任务, 迭代)；(任务, 迭代) → 回复（同一任务多次尝试时取最新一次）。
    final tasks = <String, RoundTaskRef>{};
    final replyOfTask = <String, String>{};
    final planTasks = {for (final t in run?.plan?.tasks ?? const <PlanTask>[]) t.id: t};
    if (run != null && planTasks.isNotEmpty) {
      final attempts = <String, int>{};
      for (final tr in run.tasks) {
        final rid = tr.turnKey == null ? null : replyByTurnKey[tr.turnKey];
        final task = planTasks[tr.taskId];
        if (rid == null || task == null) continue;
        tasks[rid] = RoundTaskRef(taskId: tr.taskId, title: task.title, iteration: tr.iteration);
        final key = '${tr.taskId}@${tr.iteration}';
        if (tr.attempt >= (attempts[key] ?? 0)) {
          attempts[key] = tr.attempt;
          replyOfTask[key] = rid;
        }
      }
    }
    // 循环收尾任务：循环内没有其它任务依赖它。
    final dependedOn = {
      for (final t in planTasks.values)
        if (t.inCycle) ...t.dependsOn,
    };
    final cycleSinks = [
      for (final t in planTasks.values)
        if (t.inCycle && !dependedOn.contains(t.id)) t.id,
    ];

    DateTime finishedAt(Message m) {
      final s = m.processRef?.summary;
      return s?.finishedAt ??
          (s?.startedAt != null && s?.durationMs != null ? s!.startedAt!.add(Duration(milliseconds: s.durationMs!)) : null) ??
          m.updatedAt ??
          m.createdAt;
    }

    DateTime startedAt(Message m) => m.processRef?.summary?.startedAt ?? m.createdAt;

    /// 在 [before] 之前（含 1 秒容差）最后完成的回复。
    String? latestFinishedBefore(DateTime before, String exclude) {
      Message? best;
      for (final p in replies) {
        if (p.id == exclude || p.isStreaming) continue;
        final f = finishedAt(p);
        if (f.isAfter(before.add(const Duration(seconds: 1)))) continue;
        if (best == null || f.isAfter(finishedAt(best))) best = p;
      }
      return best?.id;
    }

    final links = <String, List<UpstreamLink>>{};
    final debate = _debateLinks(replies, eventsById);
    for (final m in replies) {
      final fromDebate = debate[m.id];
      if (fromDebate != null) {
        links[m.id] = fromDebate;
        continue;
      }
      final to = m.replyToId == null ? null : canon(m.replyToId!);
      // 0. 成员之间的点名往来：回应接到发起者的回合（标交流 / 质疑 / 求助），跟进接到那条回应（标回应）。
      if (to != null && to != m.id && replyIds.contains(to)) {
        final trigger = lookup?.call(m.replyToId!);
        final asked = trigger?.call?.intent ?? m.callReply?.intent;
        if (asked != null) {
          links[m.id] = [UpstreamLink(to, UpstreamKind.call, note: asked.label)];
          continue;
        }
        final answered = m.callFollowUp?.intent ??
            (trigger?.callReply?.caller == m.authorId ? trigger!.callReply!.intent : null);
        if (answered != null) {
          links[m.id] = [
            UpstreamLink(
              to,
              UpstreamKind.callback,
              note: switch (answered) {
                CallIntent.challenge => '回应',
                CallIntent.ask => '答复',
                CallIntent.talk => '回复',
              },
            ),
          ];
          continue;
        }
      }
      // 1. 回复了本轮另一条成员消息（含回复了对方回合里用 send_message 发出、已并入回合卡片的消息）。
      if (to != null && to != m.id && replyIds.contains(to)) {
        links[m.id] = [UpstreamLink(to, UpstreamKind.reply)];
        continue;
      }
      // 1b. 同回合内调用 send_message 发出的跨成员消息：按 producerTurnKey 接到所属回合。
      final producerKey = m.meta['producerTurnKey'];
      if (producerKey is String && producerKey.isNotEmpty) {
        final producerId = replyByTurnKey[producerKey] ?? (replyIds.contains(producerKey) ? producerKey : null);
        if (producerId != null && producerId != m.id) {
          links[m.id] = [UpstreamLink(producerId, UpstreamKind.post)];
          continue;
        }
      }
      // 2. 指挥运行：按计划依赖。
      final task = tasks[m.id];
      if (task != null) {
        final plan = planTasks[task.taskId]!;
        // 循环内的依赖取同一轮迭代的回复；循环外的前置任务只跑一次，取第 1 轮的回复。
        String depKey(String dep) => (planTasks[dep]?.inCycle ?? false) ? '$dep@${task.iteration}' : '$dep@1';
        final fromDeps = <UpstreamLink>[
          for (final dep in plan.dependsOn)
            if (replyOfTask[depKey(dep)] case final p? when p != m.id) UpstreamLink(p, UpstreamKind.dispatch),
        ];
        if (fromDeps.isNotEmpty) {
          links[m.id] = fromDeps;
          continue;
        }
        if (task.iteration > 1) {
          final fromPrev = <UpstreamLink>[
            for (final s in cycleSinks)
              if (replyOfTask['$s@${task.iteration - 1}'] case final p? when p != m.id)
                UpstreamLink(p, UpstreamKind.iteration, iteration: task.iteration),
          ];
          if (fromPrev.isNotEmpty) {
            links[m.id] = fromPrev;
            continue;
          }
        }
        links[m.id] = const [UpstreamLink(root, UpstreamKind.root)];
        continue;
      }
      if (to != null && to == rootId) {
        links[m.id] = const [UpstreamLink(root, UpstreamKind.root)];
        continue;
      }
      // 3. 系统事件（派单）触发：按时间找派单前最后完成的回复。
      final event = to == null ? null : eventsById[to];
      if (event != null) {
        final p = latestFinishedBefore(event.createdAt, m.id);
        links[m.id] = [p == null ? const UpstreamLink(root, UpstreamKind.root) : UpstreamLink(p, UpstreamKind.timeline)];
        continue;
      }
      // 4. 成员主动发出的消息：接到同一成员最近开始的回合。
      if (to == null) {
        Message? own;
        for (final p in replies) {
          if (p.id == m.id || p.authorId != m.authorId) continue;
          if (startedAt(p).isAfter(m.createdAt)) continue;
          if (p.processRef == null) continue;
          if (own == null || startedAt(p).isAfter(startedAt(own))) own = p;
        }
        if (own != null) {
          links[m.id] = [UpstreamLink(own.id, UpstreamKind.post)];
          continue;
        }
      }
      // 5. 其余：你的发言。
      links[m.id] = const [UpstreamLink(root, UpstreamKind.root)];
    }
    return RoundUpstream._(links, tasks);
  }

  /// 讨论阶段的先后：立论 → 第 1 轮质询 → 第 1 轮答辩 → 第 2 轮质询 … → 裁决。
  static int debateOrder(DebateStamp s) => switch (s.phase) {
        DebatePhase.position => 0,
        DebatePhase.challenge => s.round * 3 + 1,
        DebatePhase.rebuttal => s.round * 3 + 2,
        DebatePhase.verdict || DebatePhase.done => 1 << 20,
      };

  /// 还在进行、宿主尚未写入 meta.debate 的讨论回复：按触发它的阶段事件推断阶段。
  static DebateStamp? _pendingStamp(Message m, Map<String, Message> eventsById) {
    final trigger = m.replyToId == null ? null : eventsById[m.replyToId];
    final e = trigger == null ? null : DebatePhaseEvent.of(trigger.meta);
    if (e == null || !e.isPhase || e.phase == null) return null;
    return DebateStamp(taskId: '${trigger!.meta['taskId'] ?? ''}', phase: e.phase!, round: e.round);
  }

  static Map<String, List<UpstreamLink>> _debateLinks(List<Message> replies, Map<String, Message> eventsById) {
    final stamped = <(Message, DebateStamp)>[
      for (final m in replies)
        if (DebateStamp.of(m.meta) ?? _pendingStamp(m, eventsById) case final s?) (m, s),
    ];
    if (stamped.isEmpty) return const {};
    final ids = {for (final m in replies) m.id};

    /// [member] 在阶段 [before] 之前的最后一条讨论发言。
    String? latestOf(String member, int before) {
      (Message, DebateStamp)? best;
      for (final e in stamped) {
        if (e.$1.authorId != member) continue;
        final o = debateOrder(e.$2);
        if (o >= before) continue;
        if (best == null ||
            o > debateOrder(best.$2) ||
            (o == debateOrder(best.$2) && e.$1.createdAt.isAfter(best.$1.createdAt))) {
          best = e;
        }
      }
      return best?.$1.id;
    }

    String counted(String label, int n) => n > 1 ? '$label ×$n' : label;

    final out = <String, List<UpstreamLink>>{};
    for (final (m, s) in stamped) {
      final order = debateOrder(s);
      final own = latestOf(m.authorId, order);
      final result = <UpstreamLink>[];
      switch (s.phase) {
        case DebatePhase.position:
          result.add(const UpstreamLink(root, UpstreamKind.root));
        case DebatePhase.challenge:
          final byTarget = <String, List<DebateChallengeRef>>{};
          for (final c in s.challenges) {
            final parent = latestOf(c.target, order);
            if (parent != null && parent != m.id) (byTarget[parent] ??= []).add(c);
          }
          for (final MapEntry(key: parent, value: cs) in byTarget.entries) {
            final blocking = cs.any((c) => c.severity == IssueSeverity.blocking);
            result.add(UpstreamLink(
              parent,
              UpstreamKind.challenge,
              note: '${counted('质询', cs.length)}${blocking ? ' · 阻塞' : ''}',
            ));
          }
        case DebatePhase.rebuttal:
          final byChallenge = <String, List<DebateAnswerRef>>{};
          for (final a in s.answers) {
            final viaId = a.challengeMessageId;
            final parent = viaId != null && ids.contains(viaId) ? viaId : latestOf(a.challenger, order);
            if (parent != null && parent != m.id) (byChallenge[parent] ??= []).add(a);
          }
          for (final MapEntry(key: parent, value: answers) in byChallenge.entries) {
            final outcomes = <IssueOutcome, int>{};
            for (final a in answers) {
              outcomes[a.outcome] = (outcomes[a.outcome] ?? 0) + 1;
            }
            result.add(UpstreamLink(
              parent,
              UpstreamKind.answer,
              note: [for (final MapEntry(:key, :value) in outcomes.entries) counted(key.label, value)].join(' · '),
            ));
          }
        case DebatePhase.verdict || DebatePhase.done:
          final members = {for (final (other, os) in stamped) if (os.phase != DebatePhase.verdict) other.authorId};
          for (final member in members) {
            final parent = latestOf(member, order);
            if (parent != null && parent != m.id) result.add(UpstreamLink(parent, UpstreamKind.verdict));
          }
      }
      if (result.isEmpty) {
        result.add(own != null && own != m.id
            ? UpstreamLink(own, UpstreamKind.stance)
            : const UpstreamLink(root, UpstreamKind.root));
      }
      out[m.id] = result;
    }
    return out;
  }
}
