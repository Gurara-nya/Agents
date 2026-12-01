import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/file_links.dart';
import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/platform.dart';
import '../../core/shared_clock.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/process_parse.dart';
import '../../state/room_controller.dart';
import '../../state/turn_process.dart';
import '../chat/turn_report.dart';
import '../context/approval_card.dart';
import '../context/diff_view.dart';
import '../sheets/file_preview_sheet.dart';
import '../sheets/sheet.dart';
import '../widgets/bounded_scroll.dart';
import '../widgets/clamped.dart';
import '../widgets/common.dart';
import '../widgets/markdown_text.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';
import 'process_views.dart';
import 'turn_exchange.dart';

/// 一位成员这一轮的完整工作过程。
///
/// * 「往来」（默认）：只讲三件事——谁交给他、实际收到的提示词；他的回复交给了谁；他在讨论里做的决定；
/// * 「过程」主栏：一条时间线——收到的指令 → 过程（工具、审批、变更、计划）与过程中的回复按时间穿插 → 最终回复；
///   右侧栏：文件（读过、改过的文件，逐文件看差异）与指令（执行过的命令，终端样式）；
/// * 窄屏时改为四个标签页。
///
/// 支持多窗口时在独立窗口里打开（见 ui/windows/app_windows.dart），否则用应用内弹层。
Future<void> showTurnDetail(
  BuildContext context, {
  required RoomController room,
  required ValueNotifier<Message> message,
  int tab = 0,
}) =>
    showAdaptiveSheet<void>(
      context,
      maxWidth: 1040,
      builder: (_) => TurnDetail(room: room, message: message, initialTab: tab),
    );

enum _Tab { exchange, process, commands, files }

extension on _Tab {
  String get label => switch (this) {
        _Tab.exchange => '往来',
        _Tab.process => '过程',
        _Tab.commands => '指令',
        _Tab.files => '文件',
      };
}

/// 卡片精细状态：优先消费后端 0.8 结构化 `phase`，否则按当前工具/审批/消息状态细致推断。
(String, Color, bool) turnStatus(BuildContext context, Message m, TurnProcess? p) {
  final c = context.colors;
  final app = context.dependOnInheritedWidgetOfExactType<AppScope>()?.notifier;
  String nameOf(String id) => app?.nameOf(id) ?? id;
  final ink = memberStyle(m.authorId).ink(c.isDark);
  final cur = p?.current;
  final phase = p?.summary?.phase;
  final toIds = (phase != null && phase.toMemberIds.isNotEmpty)
      ? phase.toMemberIds
      : ((p?.summary?.targetMemberIds.isNotEmpty ?? false) ? p!.summary!.targetMemberIds : m.to);
  // 宿主的阶段事件（system）只是触发者，不是收件人：旧版主机会把它当成“交给谁”，这里一律不显示。
  final toNames = [for (final id in toIds) if (id.isNotEmpty && id != systemId) nameOf(id)].join('、');
  // send_message 点名成员时带的方式（交流 / 质疑 / 求助）：写“质疑 Sol 中”，而不是“交付给 Sol 中”。
  final calling = CallIntentInfo.parse(cur?.attributes['callIntent']);
  String handingOff() => calling != null ? calling.progress(toNames) : (toNames.isEmpty ? '交付中' : '交付给 $toNames 中');
  String replying() {
    if (m.callReply case final r?) return '${r.intent.answerPhrase(nameOf(r.caller))}中';
    return toNames.isEmpty ? '回复中' : '交付给 $toNames 中';
  }

  switch (m.state) {
    case MessageState.failed:
      return ('失败', c.danger, false);
    case MessageState.cancelled:
      return ('已停止', c.textTertiary, false);
    case MessageState.uncertain:
      return ('待核对', c.warning, false);
    case MessageState.done:
      if (cur?.group == 'approvals' || phase?.code == 'awaiting_approval') return ('待审批', c.warning, true);
      return ('完成', c.success, false);
    case MessageState.streaming:
      if (phase != null) {
        switch (phase.code) {
          case 'awaiting_approval':
            return ('待审批', c.warning, true);
          case 'writing_minutes':
            return ('撰写纪要中', ink, true);
          case 'updating_board':
            return ('更新面板中', ink, true);
          case 'publishing_artifact':
            return ('发布产物中', ink, true);
          case 'handing_off':
            return (handingOff(), ink, true);
          case 'running_command':
            return ('执行命令中', ink, true);
          case 'editing_files':
            return ('编辑文件中', ink, true);
          case 'reading_files':
            return ('查阅文件中', ink, true);
          case 'searching':
            return ('检索代码中', ink, true);
          case 'received_task':
            final fromId = phase.fromMemberId ?? p?.summary?.sourceAuthorId;
            return (fromId == null ? '已收到任务' : '收到 ${nameOf(fromId)} 任务', ink, true);
          case 'thinking':
            return ('思考分析中', ink, true);
          case 'responding':
            return (replying(), ink, true);
          case 'delivered':
            return ('完成', c.success, false);
        }
      }
      if (cur?.group == 'approvals') return ('待审批', c.warning, true);
      if (cur != null) {
        final tool = (cur.attributes['tool'] ?? cur.attributes['toolName']) as String?;
        final tk = cur.attributes['toolKind'] as String?;
        if (tool == 'minutes_append') return ('撰写纪要中', ink, true);
        if (tool == 'board_upsert_item' || tool == 'board_set_focus') return ('更新面板中', ink, true);
        if (tool == 'artifact_publish') return ('发布产物中', ink, true);
        if (tool == 'send_message') return (handingOff(), ink, true);
        if (tk == 'execute' || cur.attributes['command'] is String) return ('执行命令中', ink, true);
        if (tk == 'edit' || tk == 'delete' || tk == 'move') return ('编辑文件中', ink, true);
        if (tk == 'search') return ('检索代码中', ink, true);
        if (tk == 'read') return ('查阅文件中', ink, true);
        if (cur.group == 'tools') return ('执行工具中', ink, true);
      }
      if (m.body.trim().isEmpty) return ('思考分析中', ink, true);
      return (replying(), ink, true);
  }
}

/// 卡片上的任务来源与交付去向徽章（收到 XX 任务 / 交付给 YY 中 / 已交付 YY）。
List<(String label, Color tint, IconData icon)> turnFlowBadges(
  BuildContext context,
  RoomController room,
  Message m,
  TurnProcess? p,
) {
  final c = context.colors;
  final app = AppScope.of(context);
  final ink = memberStyle(m.authorId).ink(c.isDark);
  final phase = p?.summary?.phase;
  final live = m.isStreaming || (p?.live ?? false);
  final out = <(String, Color, IconData)>[];

  final fromId = phase?.fromMemberId ??
      p?.summary?.sourceAuthorId ??
      p?.sourceMessage?.authorId ??
      (m.replyToId != null ? room.byId(m.replyToId!)?.value.authorId : null);
  // 成员之间的点名往来：写“Astra 质疑了你”“收到 Sol 的回应”，而不是笼统的“收到 XX 任务”。
  final reply = m.callReply;
  final follow = m.callFollowUp;
  if (reply != null) {
    final who = app.nameOf(reply.caller);
    out.add((
      switch (reply.intent) {
        CallIntent.challenge => '被 $who 质疑',
        CallIntent.ask => '$who 来求助',
        CallIntent.talk => '$who 来交流',
      },
      c.info,
      Icons.move_to_inbox_outlined,
    ));
  } else if (follow != null) {
    out.add((follow.intent.followUpPhrase(app.nameOf(follow.withMember)), c.info, Icons.move_to_inbox_outlined));
  } else if (fromId != null && fromId.isNotEmpty && fromId != systemId) {
    out.add(('收到 ${app.nameOf(fromId)} 任务', c.info, Icons.move_to_inbox_outlined));
  }

  final rawTo = (phase != null && phase.toMemberIds.isNotEmpty)
      ? phase.toMemberIds
      : ((p?.summary?.targetMemberIds.isNotEmpty ?? false) ? p!.summary!.targetMemberIds : m.to);
  final toNames = [for (final id in rawTo) if (id.isNotEmpty && id != systemId) app.nameOf(id)];
  if (reply != null) {
    final who = app.nameOf(reply.caller);
    if (live) {
      out.add(('${reply.intent.answerPhrase(who)}中', ink, Icons.reply_rounded));
    } else if (m.state == MessageState.done) {
      out.add((reply.wakes ? '已交回 $who · 唤醒 TA 跟进' : '已交回 $who', c.success, Icons.done_all_rounded));
    }
  } else if (toNames.isNotEmpty) {
    final who = toNames.join('、');
    if (live) {
      out.add(('交付给 $who 中', ink, Icons.send_outlined));
    } else if (m.state == MessageState.done) {
      out.add(('已交付 $who', c.success, Icons.done_all_rounded));
    }
  }
  // 回合里点名了其他成员：每位一枚徽章。
  for (final post in room.callPostsOf(m.id)) {
    final call = post.value.call;
    if (call == null) continue;
    final names = call.targets.map(app.nameOf).join('、');
    out.add((call.intent.phrase(names), ink, Icons.campaign_outlined));
  }
  return out;
}

class TurnDetail extends StatefulWidget {
  const TurnDetail({super.key, required this.room, required this.message, this.initialTab = 0, this.standalone = false});
  final RoomController room;
  final ValueNotifier<Message> message;
  final int initialTab;

  /// 在独立窗口里：铺满窗口、不显示关闭按钮（窗口自带）。
  final bool standalone;

  @override
  State<TurnDetail> createState() => _TurnDetailState();
}

class _TurnDetailState extends State<TurnDetail> {
  TurnProcess? _p;
  // 默认看「往来」；还在进行、或有操作等你审批的回合先看实时过程。
  late _Tab _tab = widget.initialTab > 0
      ? _Tab.values[widget.initialTab.clamp(0, _Tab.values.length - 1)]
      : (widget.message.value.isStreaming ||
              (_p?.live ?? false) ||
              (widget.message.value.processRef?.summary?.counts.approvalsPending ?? 0) > 0 ||
              (_p?.summary?.counts.approvalsPending ?? 0) > 0)
          ? _Tab.process
          : _Tab.exchange;
  _Tab _side = _Tab.files;
  final _open = <String>{};
  final _closed = <String>{};
  final ScrollController _timelineScroll = ScrollController();
  final TextEditingController _steerCtrl = TextEditingController();
  late bool _followLatest = widget.message.value.isStreaming;

  /// 用户的手指 / 鼠标正在拖动时间线：这时“跟随最新”不去抢滚动位置。
  bool _userDragging = false;
  bool _listeningClock = false;
  bool _contextOpen = false;
  bool _loadingContext = false;
  TurnContext? _turnContext;
  String? _contextError;
  bool _steering = false;
  SteerReceipt? _lastSteer;
  String? _steerError;

  Listenable? _merged;

  void _onClockTick() {
    if (mounted) setState(() {});
  }

  void _rebuildMerged() {
    final companions = widget.room.companionPostsOf(widget.message.value.id);
    _merged = Listenable.merge([widget.message, ...companions, ?_p]);
  }

  void _attachProcess() {
    final ref = widget.message.value.processRef;
    if (ref == null) return;
    final next = widget.room.process(ref.turnKey, initialSummary: ref.summary);
    if (identical(_p, next)) return;
    _p?.removeListener(_onContentUpdate);
    _p = next;
    if (_p!.live) _followLatest = true;
    if (widget.room.capabilities.fileEvidence) {
      unawaited(_p!.ensureSteps());
      unawaited(_p!.loadFiles());
    } else {
      unawaited(_p!.ensureSteps().then((_) => _p?.ensureFileDetails()));
    }
    _p!.addListener(_onContentUpdate);
    _rebuildMerged();
  }

  @override
  void initState() {
    super.initState();
    _attachProcess();
    widget.message.addListener(_onContentUpdate);
    _rebuildMerged();
    if (_followLatest) _scheduleFollowScroll(jump: true);
  }

  @override
  void didUpdateWidget(covariant TurnDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.message, widget.message) || !identical(oldWidget.room, widget.room)) {
      oldWidget.message.removeListener(_onContentUpdate);
      _p?.removeListener(_onContentUpdate);
      _p = null;
      _attachProcess();
      widget.message.addListener(_onContentUpdate);
      _rebuildMerged();
    }
  }

  @override
  void dispose() {
    widget.message.removeListener(_onContentUpdate);
    _p?.removeListener(_onContentUpdate);
    _timelineScroll.dispose();
    _steerCtrl.dispose();
    if (_listeningClock) {
      SharedClock.instance.removeListener(_onClockTick);
      _listeningClock = false;
    }
    super.dispose();
  }

  void _onContentUpdate() {
    if (_p == null && widget.message.value.processRef != null) {
      _attachProcess();
      if (mounted) setState(() {});
    }
    if (_followLatest) _scheduleFollowScroll();
  }

  void _scheduleFollowScroll({bool jump = false, int attempt = 0}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_followLatest || !_timelineScroll.hasClients || _userDragging) return;
      final pos = _timelineScroll.position;
      final max = pos.maxScrollExtent;
      if (jump) {
        pos.jumpTo(max);
        // 时间线是懒加载的，总高度起初是估算值：跳过去以后再确认几次，直到真正到底。
        if (attempt < 4) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !_timelineScroll.hasClients) return;
            final p = _timelineScroll.position;
            if (p.maxScrollExtent - p.pixels > 1) _scheduleFollowScroll(jump: true, attempt: attempt + 1);
          });
        }
      } else if ((max - pos.pixels).abs() > 2) {
        unawaited(_timelineScroll.animateTo(max, duration: const Duration(milliseconds: 220), curve: Curves.easeOut));
      }
    });
  }

  bool get _isLive => widget.message.value.isStreaming || (_p?.live ?? false);

  /// 时间线的滚动：往回看就暂停跟随；回合还在进行时，拉回到底部又自动恢复跟随。
  /// 只看时间线自己的滚动（depth 0），里面的代码块、差异横向滚动不算。
  bool _onTimelineScroll(ScrollNotification n) {
    if (n.depth != 0) return false;
    if (n is ScrollStartNotification) {
      if (n.dragDetails != null) _userDragging = true;
    } else if (n is ScrollEndNotification) {
      _userDragging = false;
      final m = n.metrics;
      if (!_followLatest && _isLive && m.maxScrollExtent - m.pixels < 24) {
        setState(() => _followLatest = true);
      }
    } else if (_followLatest) {
      if (n is UserScrollNotification && n.direction == ScrollDirection.forward) {
        setState(() => _followLatest = false);
      } else if (n is ScrollUpdateNotification && n.dragDetails != null && (n.scrollDelta ?? 0) < -4) {
        setState(() => _followLatest = false);
      }
    }
    return false;
  }

  void _toggleFollow() {
    final next = !_followLatest;
    setState(() => _followLatest = next);
    if (next) _scheduleFollowScroll();
  }

  Future<void> _toggleContext() async {
    final next = !_contextOpen;
    setState(() => _contextOpen = next);
    if (!next || _turnContext != null || _loadingContext) return;
    final key = widget.message.value.processRef?.turnKey ?? widget.message.value.id;
    setState(() {
      _loadingContext = true;
      _contextError = null;
    });
    try {
      final ctx = await widget.room.backend.turnContext(widget.room.roomId, key);
      if (mounted) setState(() => _turnContext = ctx);
    } on Object catch (e) {
      if (mounted) setState(() => _contextError = '$e');
    } finally {
      if (mounted) setState(() => _loadingContext = false);
    }
  }

  Future<void> _sendSteer(AppController app, Message m) async {
    final text = _steerCtrl.text.trim();
    final key = m.processRef?.turnKey ?? m.id;
    if (text.isEmpty || _steering) return;
    setState(() {
      _steering = true;
      _steerError = null;
    });
    try {
      final receipt = await app.steerMember(widget.room.roomId, m.authorId, turnKey: key, text: text);
      if (mounted) {
        _steerCtrl.clear();
        setState(() => _lastSteer = receipt);
      }
    } on Object catch (e) {
      if (mounted) setState(() => _steerError = '$e');
    } finally {
      if (mounted) setState(() => _steering = false);
    }
  }

  void _syncClock(bool live) {
    if (live && !_listeningClock) {
      SharedClock.instance.addListener(_onClockTick);
      _listeningClock = true;
    } else if (!live && _listeningClock) {
      SharedClock.instance.removeListener(_onClockTick);
      _listeningClock = false;
    }
  }

  bool _isOpen(ProcessStep s) =>
      _open.contains(s.id) || (!_closed.contains(s.id) && (s.status.isLive || s.status.isBad));

  void _toggle(ProcessStep s) {
    final open = _isOpen(s);
    setState(() {
      if (open) {
        _open.remove(s.id);
        _closed.add(s.id);
      } else {
        _closed.remove(s.id);
        _open.add(s.id);
      }
    });
    if (!open) _p?.ensureDetail(s);
  }

  @override
  Widget build(BuildContext context) {
    final content = ListenableBuilder(
      listenable: _merged ?? widget.message,
      builder: (context, _) => _build(context),
    );
    if (widget.standalone) return content;
    return SizedBox(height: MediaQuery.sizeOf(context).height * 0.86 - 32, child: content);
  }

  Widget _build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final m = widget.message.value;
    final p = _p;
    final run = p?.panel?.run;
    final live = m.isStreaming || (run?.live ?? false);
    _syncClock(live);
    final (status, tone, statusLive) = turnStatus(context, m, p);
    final ink = memberStyle(m.authorId, name: app.nameOf(m.authorId)).ink(c.isDark);
    final elapsed = run == null
        ? null
        : (live && run.startedAt != null ? DateTime.now().difference(run.startedAt!).inMilliseconds : run.durationMs);
    final usage = p?.usage ?? const TurnUsage();
    final actions = p?.actions ?? const <(ProcessStep, StepAction)>[];
    final commands = actions.where((a) => a.$2.isCommand || a.$2.kind == ActionKind.mcp).length;
    final files = p?.files ?? const <FileTouch>[];
    final fileCount = p?.fileEvidence?.items.length ?? files.length;
    final s = run?.agentSettings ?? const {};
    final meta = [
      ?run?.model,
      if (s['reasoningEffort'] is String) '思考 ${s['reasoningEffort']}',
      if (s['agyMode'] is String) '模式 ${s['agyMode']}',
      if (run?.startedAt != null) '开始于 ${hms(run!.startedAt)}',
      if (elapsed != null) (live ? '已用 ' : '用时 ') + fmtMs(elapsed),
    ].join(' · ');
    final counts = {
      _Tab.exchange: 0,
      _Tab.process: p?.timeline.length ?? 0,
      _Tab.commands: commands,
      _Tab.files: fileCount,
    };

    final flowBadges = turnFlowBadges(context, widget.room, m, p);
    // 手机宽度：「跟随最新」「停止回复」只留图标，成员名字和状态才放得下。
    final narrow = MediaQuery.sizeOf(context).width < 560;
    final header = Padding(
      padding: EdgeInsets.fromLTRB(20, widget.standalone ? 14 : 16, 12, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MemberAvatar(
            memberId: m.authorId,
            size: narrow ? 32 : 40,
            status: statusLive ? MemberStatus.streaming : null,
            ring: statusLive,
          ),
          SizedBox(width: narrow ? 10 : 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text.rich(
                        TextSpan(children: [
                          TextSpan(text: app.nameOf(m.authorId), style: TextStyle(color: ink, fontWeight: FontWeight.w600)),
                          if (m.to.isNotEmpty)
                            TextSpan(
                              text: '  →  ${m.to.map(app.nameOf).join('、')}',
                              style: TextStyle(color: c.textSecondary, fontWeight: FontWeight.w400),
                            ),
                        ]),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 16),
                      ),
                    ),
                    const SizedBox(width: 10),
                    _StatusChip(label: status, color: tone, live: statusLive),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  meta.isEmpty ? clockLabel(m.createdAt) : meta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
                if (run?.cwd != null && run!.cwd!.isNotEmpty)
                  Text(run.cwd!, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 11, color: c.textTertiary)),
                if (flowBadges.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final (label, tint, icon) in flowBadges) Tag(label, color: tint, icon: icon),
                    ],
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          _FollowTogglePill(active: _followLatest, onTap: _toggleFollow, compact: narrow),
          if (live || statusLive) ...[
            const SizedBox(width: 6),
            StopTurnButton(memberId: m.authorId, roomId: widget.room.roomId, turnKey: m.processRef?.turnKey, compact: narrow),
          ],
          if (!widget.standalone) ...[
            const SizedBox(width: 4),
            IconAction(icon: Icons.close_rounded, tooltip: '关闭', onTap: () => Navigator.of(context).maybePop()),
          ],
        ],
      ),
    );

    return LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= 860;
        final main = _timeline(context, m, p, ink);
        final exchange = TurnExchange(room: widget.room, message: m, fallbackSource: p?.sourceMessage);
        final body = wide
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: SegmentedPill<_Tab>(
                        values: const [_Tab.exchange, _Tab.process],
                        selected: _tab == _Tab.exchange ? _Tab.exchange : _Tab.process,
                        label: (t) => t == _Tab.exchange ? '往来：收到、回复、决定' : '过程：工具、文件、指令',
                        onChanged: (t) => setState(() => _tab = t),
                      ),
                    ),
                  ),
                  Divider(height: 1, color: c.divider),
                  Expanded(
                    child: _tab == _Tab.exchange
                        ? exchange
                        : Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(child: main),
                              Container(
                                width: box.maxWidth >= 1100 ? 420 : 360,
                                decoration: BoxDecoration(border: Border(left: BorderSide(color: c.divider))),
                                child: _sidebar(context, m, p, counts),
                              ),
                            ],
                          ),
                  ),
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                    child: SegmentedPill<_Tab>(
                      values: _Tab.values,
                      selected: _tab,
                      label: (t) => counts[t] == 0 ? t.label : '${t.label} ${counts[t]}',
                      onChanged: (t) => setState(() => _tab = t),
                    ),
                  ),
                  Divider(height: 1, color: c.divider),
                  Expanded(
                    child: switch (_tab) {
                      _Tab.exchange => exchange,
                      _Tab.process => main,
                      _Tab.commands => _commandsList(context, m, p),
                      _Tab.files => _filesList(context, p),
                    },
                  ),
                ],
              );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            header,
            if (!usage.isEmpty) Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 10), child: UsageDetail(usage: usage)),
            if (wide) Divider(height: 1, color: c.divider),
            Expanded(child: body),
            if ((live || statusLive) && (app.capabilities.turnsSteer || app.isDemo))
              _buildSteerBar(context, app, m),
          ],
        );
      },
    );
  }

  // -------------------------------------------------------------------------
  // 主栏：收到的指令 → 过程与过程回复（按时间）→ 最终回复
  // -------------------------------------------------------------------------

  Widget _timeline(BuildContext context, Message m, TurnProcess? p, Color ink) {
    final c = context.colors;
    final app = AppScope.of(context);
    final steps = p?.timeline ?? const <ProcessStep>[];
    final localSrc = m.replyToId == null ? null : widget.room.byId(m.replyToId!)?.value;
    final remoteSrc = localSrc == null ? p?.sourceMessage : null;
    final srcAuthor = localSrc?.authorId ?? (remoteSrc?.authorId.isNotEmpty == true ? remoteSrc!.authorId : null);
    final srcBody = localSrc?.body ?? remoteSrc?.body;
    final srcTime = localSrc?.createdAt ?? remoteSrc?.createdAt;
    final srcTruncated = remoteSrc?.truncated ?? false;
    // 懒加载：只构建、排版屏幕上看得见的条目（长回合有上百步，流式输出时每帧都要刷新）。
    final items = <Widget>[
        _RailEntry(
          time: srcTime,
          icon: Icons.move_to_inbox_outlined,
          tone: c.accent,
          label: srcAuthor == null ? '收到的指令' : '收到的指令 · 来自 ${app.nameOf(srcAuthor)}',
          child: srcBody == null
              ? Text('没有找到触发这一轮的消息（可能在更早的记录里）。', style: TextStyle(fontSize: 12.5, color: c.textTertiary))
              : _Bubble(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ClampedContent(maxHeight: 180, child: MarkdownText(srcBody, fontSize: 13, color: c.textSecondary)),
                      if (srcTruncated)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text('触发消息较长，已截断显示前 4096 字符。', style: TextStyle(fontSize: 11, color: c.textTertiary)),
                        ),
                    ],
                  ),
                ),
        ),
        if (app.capabilities.turnContext || app.isDemo)
          _buildContextEntry(context, app),
        if (p == null)
          _RailEntry(
            icon: Icons.history_toggle_off_rounded,
            tone: c.textTertiary,
            label: m.toolCalls.isEmpty ? '这条回复没有记录工作过程' : '旧消息：只保留了工具摘要',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final t in m.toolCalls)
                  Text('· ${t.detail ?? t.title}', style: monoStyle(context, size: 11.5, color: c.textSecondary)),
              ],
            ),
          )
        else if (!p.stepsLoaded && p.error == null)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 1.8))),
          ),
        for (final s in steps)
          if (s.kind == 'narration' || s.kind == 'summary')
            _RailEntry(
              time: s.startedAt,
              icon: s.kind == 'summary' ? Icons.auto_awesome_outlined : Icons.chat_bubble_outline_rounded,
              tone: ink,
              label: s.kind == 'summary' ? '模型公开摘要' : (s.title == '阶段性回答' ? '阶段性回答' : '过程回复'),
              live: s.status.isLive,
              child: _Bubble(
                accent: ink,
                child: MarkdownText(
                  (p!.textOf(s.id) ?? s.title).trim(),
                  fontSize: 13,
                  color: c.textSecondary,
                  caretColor: s.status.isLive ? ink : null,
                ),
              ),
            )
          else
            _TimelineRow(
              p: p!,
              step: s,
              ink: ink,
              open: _isOpen(s),
              last: false,
              onTap: () => _toggle(s),
              body: _StepBody(p: p, room: widget.room, step: s, ink: ink),
            ),
        _RailEntry(
          time: m.isStreaming ? null : m.createdAt,
          icon: m.isStreaming ? Icons.more_horiz_rounded : Icons.mark_chat_read_outlined,
          tone: m.isStreaming ? ink : c.success,
          label: m.isStreaming ? '正在回复' : '最终回复',
          badge: widget.room.effectiveRecipientsOf(m).isEmpty
              ? null
              : (m.isStreaming
                  ? '将交付给 ${widget.room.effectiveRecipientsOf(m).map(app.nameOf).join('、')}'
                  : '已交付 ${widget.room.effectiveRecipientsOf(m).map(app.nameOf).join('、')}'),
          last: true,
          live: m.isStreaming,
          child: _Bubble(
            strong: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                widget.room.effectiveBodyOf(m).trim().isEmpty
                    ? Text(m.isStreaming ? '还在思考…' : '（没有正文）', style: TextStyle(fontSize: 13, color: c.textTertiary))
                    : MarkdownText(widget.room.effectiveBodyOf(m), fontSize: 13.5, caretColor: m.isStreaming ? ink : null),
                if (widget.room.turnReportOf(m) case final report?) ...[
                  const SizedBox(height: 8),
                  TurnReport(text: report),
                ],
              ],
            ),
          ),
        ),
    ];
    return NotificationListener<ScrollNotification>(
      onNotification: _onTimelineScroll,
      child: ListView.builder(
        controller: _timelineScroll,
        padding: const EdgeInsets.fromLTRB(14, 12, 18, 28),
        itemCount: items.length,
        itemBuilder: (context, i) => items[i],
      ),
    );
  }

  // -------------------------------------------------------------------------
  // F12：本轮上下文（TA 看到了什么） & F13：回合进行中热注入插话
  // -------------------------------------------------------------------------

  Widget _buildContextEntry(BuildContext context, AppController app) {
    final c = context.colors;
    final ctx = _turnContext;
    return _RailEntry(
      icon: Icons.visibility_outlined,
      tone: c.info,
      label: 'TA 看到了什么（本轮上下文）',
      badge: ctx == null ? null : '约 ${ctx.estimatedTokens} tok · ${ctx.charCount} 字',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Pressable(
            onTap: _toggleContext,
            pressScale: 0.99,
            builder: (context, hi, _) => Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: hi ? c.hover : c.card,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.paneBorder),
              ),
              child: Row(
                children: [
                  Icon(_contextOpen ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 16, color: c.info),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _contextOpen ? '收起本轮实际提交的上下文分段' : '展开查看本轮提交的提示词、记忆、看板焦点与消息分段',
                      style: TextStyle(fontSize: 12, color: c.textSecondary),
                    ),
                  ),
                  if (_loadingContext)
                    const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8)),
                ],
              ),
            ),
          ),
          if (_contextOpen) ...[
            const SizedBox(height: 8),
            if (_contextError != null)
              Text(_contextError!, style: TextStyle(fontSize: 12, color: c.danger))
            else if (ctx != null)
              _TurnContextCard(
                contextData: ctx,
                onJumpMessage: (mid) {
                  if (!widget.standalone) Navigator.of(context).maybePop();
                  unawaited(widget.room.jumpTo(mid));
                },
                onPreviewAttachment: (aid) => showFilePreviewSheet(
                  context,
                  PreviewTarget.attachment(roomId: widget.room.roomId, attachmentId: aid, title: aid),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildSteerBar(BuildContext context, AppController app, Message m) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
      decoration: BoxDecoration(
        color: c.card,
        border: Border(top: BorderSide(color: c.divider)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_lastSteer != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Icon(Icons.bolt_rounded, size: 14, color: c.success),
                  const SizedBox(width: 5),
                  Text(_lastSteer!.label, style: TextStyle(fontSize: 11.5, color: c.success, fontWeight: FontWeight.w500)),
                ],
              ),
            ),
          if (_steerError != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(_steerError!, style: TextStyle(fontSize: 11.5, color: c.danger)),
            ),
          Row(
            children: [
              Expanded(
                child: Focus(
                  onKeyEvent: (_, e) {
                    if (e is KeyDownEvent &&
                        HardwareKeyboard.instance.isControlPressed &&
                        (e.logicalKey == LogicalKeyboardKey.enter || e.logicalKey == LogicalKeyboardKey.numpadEnter)) {
                      unawaited(_sendSteer(app, m));
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: TextField(
                    controller: _steerCtrl,
                    style: TextStyle(fontSize: 12.5, color: c.text),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: isPhone
                          ? '回合进行中插话给 ${app.nameOf(m.authorId)}…'
                          : '回合进行中插话给 ${app.nameOf(m.authorId)}（Ctrl+Enter 热注入）…',
                      hintStyle: TextStyle(fontSize: 12, color: c.textTertiary),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _steering ? null : () => _sendSteer(app, m),
                icon: _steering
                    ? const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8, color: Colors.white))
                    : const Icon(Icons.campaign_outlined, size: 16),
                label: const Text('插话'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------------------
  // 右侧栏：文件 / 指令
  // -------------------------------------------------------------------------

  Widget _sidebar(BuildContext context, Message m, TurnProcess? p, Map<_Tab, int> counts) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
          child: SegmentedPill<_Tab>(
            values: const [_Tab.files, _Tab.commands],
            selected: _side,
            height: 30,
            label: (t) => counts[t] == 0 ? t.label : '${t.label} ${counts[t]}',
            onChanged: (t) => setState(() => _side = t),
          ),
        ),
        Divider(height: 1, color: c.divider),
        Expanded(child: _side == _Tab.files ? _filesList(context, p) : _commandsList(context, m, p, sidebar: true)),
      ],
    );
  }

  Widget _commandsList(BuildContext context, Message m, TurnProcess? p, {bool sidebar = false}) {
    if (p == null) return const _Empty('这条回复没有记录工作过程。');
    final actions = p.actions;
    final commands = [for (final a in actions) if (a.$2.isCommand) a];
    final tools = [for (final a in actions) if (!a.$2.isCommand && a.$2.kind == ActionKind.mcp) a];
    final approvals = p.stepsOf('approvals');
    if (commands.isEmpty && tools.isEmpty) return const _Empty('这一轮没有执行命令或调用圆桌工具。');
    return ListView(
      padding: EdgeInsets.fromLTRB(sidebar ? 12 : 20, 12, sidebar ? 12 : 20, 24),
      children: [
        if (commands.isNotEmpty) ...[
          _SectionTitle('执行的命令', count: commands.length),
          for (final (s, a) in commands)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _CommandBlock(p: p, room: widget.room, step: s, action: a, approvals: approvals),
            ),
        ],
        if (tools.isNotEmpty) ...[
          const SizedBox(height: 6),
          _SectionTitle('圆桌工具', count: tools.length),
          for (final (s, a) in tools)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _CommandBlock(p: p, room: widget.room, step: s, action: a, approvals: approvals),
            ),
        ],
      ],
    );
  }

  Widget _filesList(BuildContext context, TurnProcess? p) {
    if (p == null) return const _Empty('这条回复没有记录工作过程。');
    final ev = p.fileEvidence;
    if (ev != null) {
      final changed = [for (final f in ev.items) if (f.changed && !f.proposed) f];
      final proposed = [for (final f in ev.items) if (f.proposed) f];
      final read = [for (final f in ev.items) if (!f.changed && !f.proposed) f];
      if (ev.items.isEmpty) return const _Empty('这一轮没有读写文件。');
      return ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
        children: [
          if (changed.isNotEmpty) ...[
            _SectionTitle('改动的文件', count: changed.length, trailing: _evidenceTotals(context, changed)),
            for (final f in changed) _TurnFileRow(key: ValueKey(f.id), p: p, file: f, initiallyOpen: changed.length == 1),
            const SizedBox(height: 14),
          ],
          if (proposed.isNotEmpty) ...[
            _SectionTitle('待审提案', count: proposed.length, trailing: _evidenceTotals(context, proposed)),
            for (final f in proposed)
              _TurnFileRow(key: ValueKey(f.id), p: p, file: f, initiallyOpen: changed.isEmpty && proposed.length == 1),
            const SizedBox(height: 14),
          ],
          if (read.isNotEmpty) ...[
            _SectionTitle('读取的文件', count: read.length),
            for (final f in read) _TurnFileRow(key: ValueKey(f.id), p: p, file: f),
          ],
        ],
      );
    }
    if (p.filesLoading && p.files.isEmpty) {
      return const Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 1.8)));
    }
    final files = p.files;
    final changed = [for (final f in files) if (f.changed) f];
    final read = [for (final f in files) if (!f.changed) f];
    if (files.isEmpty) return const _Empty('这一轮没有读写文件。');
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
      children: [
        if (changed.isNotEmpty) ...[
          _SectionTitle('改动的文件', count: changed.length, trailing: _totals(context, changed)),
          for (final f in changed) _FileTouchRow(key: ValueKey(f.path), file: f, initiallyOpen: changed.length == 1),
          const SizedBox(height: 14),
        ],
        if (read.isNotEmpty) ...[
          _SectionTitle('读取的文件', count: read.length),
          for (final f in read) _FileTouchRow(key: ValueKey(f.path), file: f),
        ],
      ],
    );
  }

  Widget _evidenceTotals(BuildContext context, List<TurnFileEvidence> files) {
    final c = context.colors;
    final add = files.fold(0, (a, f) => a + (f.additions ?? 0));
    final del = files.fold(0, (a, f) => a + (f.deletions ?? 0));
    final incomplete = files.any((f) => !f.statsComplete);
    if (add == 0 && del == 0 && !incomplete) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (add > 0 || del > 0)
          Text.rich(
            TextSpan(children: [
              if (add > 0) TextSpan(text: '+$add', style: TextStyle(color: c.success)),
              if (add > 0 && del > 0) const TextSpan(text: '  '),
              if (del > 0) TextSpan(text: '−$del', style: TextStyle(color: c.danger)),
            ]),
            style: monoStyle(context, size: 11.5),
          ),
        if (incomplete) ...[
          if (add > 0 || del > 0) const SizedBox(width: 6),
          Tag('部分行统计待补全', color: c.textTertiary),
        ],
      ],
    );
  }

  Widget _totals(BuildContext context, List<FileTouch> files) {
    final c = context.colors;
    final add = files.fold(0, (a, f) => a + f.additions), del = files.fold(0, (a, f) => a + f.deletions);
    if (add == 0 && del == 0) return const SizedBox.shrink();
    return Text.rich(
      TextSpan(children: [
        if (add > 0) TextSpan(text: '+$add', style: TextStyle(color: c.success)),
        if (add > 0 && del > 0) const TextSpan(text: '  '),
        if (del > 0) TextSpan(text: '−$del', style: TextStyle(color: c.danger)),
      ]),
      style: monoStyle(context, size: 11.5),
    );
  }
}

/// 时间线上的一条（收到的指令、过程回复、最终回复）：时间、节点、标签，下面是内容。
class _RailEntry extends StatelessWidget {
  const _RailEntry({
    this.time,
    required this.icon,
    required this.tone,
    required this.label,
    this.badge,
    required this.child,
    this.last = false,
    this.live = false,
  });

  final DateTime? time;
  final IconData icon;
  final Color tone;
  final String label;
  final String? badge;
  final Widget child;
  final bool last;
  final bool live;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Stack(
      children: [
        if (!last)
          Positioned(
            left: 72.25,
            top: 26,
            bottom: 0,
            width: 1.5,
            child: ColoredBox(color: c.divider),
          ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 62,
              child: Padding(
                padding: const EdgeInsets.only(top: 7),
                child: Text(hms(time), style: monoStyle(context, size: 10.5, color: c.textTertiary)),
              ),
            ),
            SizedBox(
              width: 22,
              child: Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Center(
                  child: Container(
                    width: 16,
                    height: 16,
                    decoration: BoxDecoration(color: tone.withValues(alpha: 0.15), shape: BoxShape.circle),
                    child: live
                        ? Padding(padding: const EdgeInsets.all(3), child: CircularProgressIndicator(strokeWidth: 1.4, color: tone))
                        : Icon(icon, size: 10, color: tone),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(6, 5, 4, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.textSecondary),
                          ),
                        ),
                        if (badge != null) ...[
                          const SizedBox(width: 8),
                          Flexible(child: Tag(badge!, color: tone)),
                        ],
                      ],
                    ),
                    const SizedBox(height: 6),
                    child,
                  ],
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _TurnContextCard extends StatefulWidget {
  const _TurnContextCard({
    required this.contextData,
    required this.onJumpMessage,
    required this.onPreviewAttachment,
  });

  final TurnContext contextData;
  final ValueChanged<String> onJumpMessage;
  final ValueChanged<String> onPreviewAttachment;

  @override
  State<_TurnContextCard> createState() => _TurnContextCardState();
}

class _TurnContextCardState extends State<_TurnContextCard> {
  final Set<int> _expanded = {};

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final data = widget.contextData;
    final ratio = data.budgetTokens > 0 ? (data.estimatedTokens / data.budgetTokens).clamp(0.0, 1.0) : 0.0;
    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.info.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '估算 ${data.estimatedTokens} tokens${data.budgetTokens > 0 ? ' / 预算 ${data.budgetTokens}' : ''}',
                style: monoStyle(context, size: 11.5, weight: FontWeight.w500, color: c.text),
              ),
              const Spacer(),
              Text('${data.charCount} 字符 · ${data.segments.length} 分段', style: TextStyle(fontSize: 11, color: c.textTertiary)),
            ],
          ),
          if (data.budgetTokens > 0) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: ratio,
                minHeight: 4,
                backgroundColor: c.divider,
                color: ratio > 0.85 ? c.warning : c.info,
              ),
            ),
          ],
          const SizedBox(height: 8),
          for (var i = 0; i < data.segments.length; i++) ...[
            _buildSegment(context, i, data.segments[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildSegment(BuildContext context, int index, TurnContextSegment seg) {
    final c = context.colors;
    final open = _expanded.contains(index);
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.025),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Pressable(
            onTap: () => setState(() => open ? _expanded.remove(index) : _expanded.add(index)),
            builder: (context, _, _) => Row(
              children: [
                Icon(open ? Icons.expand_less_rounded : Icons.chevron_right_rounded, size: 15, color: c.textTertiary),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(seg.title, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.text)),
                ),
                Tag('${seg.chars} 字', mono: true),
              ],
            ),
          ),
          if (seg.preview.isNotEmpty && !open) ...[
            const SizedBox(height: 3),
            Text(seg.preview, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
          ],
          if (open && seg.text.isNotEmpty) ...[
            const SizedBox(height: 6),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(8)),
              child: SelectableText(seg.text, style: monoStyle(context, size: 11)),
            ),
          ],
          if (seg.messageIds.isNotEmpty || seg.attachmentIds.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 5,
              children: [
                for (final mid in seg.messageIds.take(6))
                  Pressable(
                    onTap: () => widget.onJumpMessage(mid),
                    child: Tag('跳转 $mid', icon: Icons.north_east_rounded, color: c.accent),
                  ),
                for (final aid in seg.attachmentIds.take(6))
                  Pressable(
                    onTap: () => widget.onPreviewAttachment(aid),
                    child: Tag('附件 $aid', icon: Icons.attach_file_rounded, color: c.info),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({required this.child, this.accent, this.strong = false});
  final Widget child;
  final Color? accent;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
      decoration: BoxDecoration(
        color: strong ? c.card : (c.isDark ? Colors.white.withValues(alpha: 0.025) : Colors.black.withValues(alpha: 0.02)),
        borderRadius: BorderRadius.circular(12),
        border: accent == null ? null : Border(left: BorderSide(color: accent!.withValues(alpha: 0.45), width: 2)),
      ),
      child: child,
    );
  }
}

// ===========================================================================
// 组件
// ===========================================================================

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label, required this.color, required this.live});
  final String label;
  final Color color;
  final bool live;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.fromLTRB(7, 2.5, 8, 2.5),
        decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(9)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (live)
              Padding(
                padding: const EdgeInsets.only(right: 5),
                child: SizedBox(width: 9, height: 9, child: CircularProgressIndicator(strokeWidth: 1.4, color: color)),
              )
            else
              Padding(
                padding: const EdgeInsets.only(right: 5),
                child: Container(width: 6, height: 6, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
              ),
            Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: color)),
          ],
        ),
      );
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text, {this.count, this.trailing});
  final String text;
  final int? count;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Text(text, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.textSecondary)),
          if (count != null) ...[
            const SizedBox(width: 6),
            Text('$count', style: monoStyle(context, size: 11, color: c.textTertiary)),
          ],
          const Spacer(),
          ?trailing,
        ],
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty(this.text);
  final String text;

  @override
  Widget build(BuildContext context) =>
      Center(child: Text(text, style: TextStyle(fontSize: 12.5, color: context.colors.textTertiary)));
}

/// 时间线的一行：时间、状态、图标、一行摘要；点开显示这一步的内容。
class _TimelineRow extends StatelessWidget {
  const _TimelineRow({
    required this.p,
    required this.step,
    required this.ink,
    required this.open,
    required this.last,
    required this.onTap,
    required this.body,
  });

  final TurnProcess p;
  final ProcessStep step;
  final Color ink;
  final bool open;
  final bool last;
  final VoidCallback onTap;
  final Widget body;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = step;
    final a = actionOf(s);
    final duration = s.durationMs ?? a?.durationMs;
    final mono = a?.isCommand == true || s.group == 'changes';
    final expandable = s.hasDetail || s.hasText || s.group == 'approvals' || s.kind == 'plan' || stepArgumentEntries(s).isNotEmpty;
    return Stack(
      children: [
        if (!last)
          Positioned(
            left: 72.25,
            top: 25,
            bottom: 0,
            width: 1.5,
            child: ColoredBox(color: c.divider),
          ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 62,
              child: Padding(
                padding: const EdgeInsets.only(top: 7),
                child: Text(hms(s.startedAt), style: monoStyle(context, size: 10.5, color: c.textTertiary)),
              ),
            ),
            // 节点图标（竖线由外层 Stack 定位，避免 IntrinsicHeight 与内嵌 DiffView 的 LayoutBuilder 冲突）。
            SizedBox(
              width: 22,
              child: Padding(
                padding: const EdgeInsets.only(top: 7),
                child: Center(child: StepStatusIcon(status: s.status, ink: ink, size: 14)),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Pressable(
                    onTap: expandable ? onTap : null,
                    pressScale: 0.995,
                    builder: (context, hi, _) => Container(
                      padding: const EdgeInsets.fromLTRB(6, 5, 4, 5),
                      decoration: BoxDecoration(color: hi ? c.hover : Colors.transparent, borderRadius: BorderRadius.circular(8)),
                      child: Row(
                        children: [
                          Icon(stepIcon(s), size: 15, color: c.textTertiary),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              stepHeadline(p, s, nameOf: AppScope.of(context).nameOf),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: mono
                                  ? monoStyle(context, size: 12, color: c.text)
                                  : TextStyle(fontSize: 13, color: c.text),
                            ),
                          ),
                          if (a?.exitCode != null && a!.exitCode != 0) ...[
                            const SizedBox(width: 6),
                            Tag('exit ${a.exitCode}', color: c.danger, mono: true),
                          ],
                          if (duration != null && !s.status.isLive) ...[
                            const SizedBox(width: 8),
                            Text(fmtMs(duration), style: monoStyle(context, size: 10.5, color: c.textTertiary)),
                          ],
                          if (expandable)
                            AnimatedRotation(
                              turns: open ? 0.25 : 0,
                              duration: Motion.fast,
                              child: Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
                            ),
                        ],
                      ),
                    ),
                  ),
                  AnimatedSize(
                    duration: Motion.medium,
                    curve: Motion.emphasized,
                    alignment: Alignment.topLeft,
                    child: open && expandable
                        ? Padding(padding: const EdgeInsets.fromLTRB(6, 4, 0, 8), child: body)
                        : const SizedBox(width: double.infinity),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      ],
    );
  }
}

/// 一步的内容：按类型选择渲染方式。
class _StepBody extends StatelessWidget {
  const _StepBody({required this.p, required this.room, required this.step, required this.ink});
  final TurnProcess p;
  final RoomController room;
  final ProcessStep step;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = step;
    final text = p.textOf(s.id);
    final loading = s.hasText && text == null && !p.failedDetails.contains(s.id);
    if (loading) WidgetsBinding.instance.addPostFrameCallback((_) => p.ensureDetail(s));
    final detail = p.details[s.id];
    final more = detail?.nextOffset != null ? () => p.loadDetail(s.id, more: true) : null;

    if (s.kind == 'narration' || s.kind == 'summary' || s.kind == 'toolProgress') {
      return MarkdownText((text ?? s.title).trim(), fontSize: 13, color: c.textSecondary, caretColor: s.status.isLive ? ink : null);
    }
    if (s.kind == 'plan') {
      final items = TurnProcess.parsePlan(text ?? '');
      if (items.isEmpty) return Text(text ?? '计划尚未公开', style: TextStyle(fontSize: 12.5, color: c.textSecondary));
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final item in items)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: item.done
                        ? Icon(Icons.check_circle_rounded, size: 14, color: c.success)
                        : item.active
                            ? SizedBox(width: 14, height: 14, child: Padding(padding: const EdgeInsets.all(2), child: CircularProgressIndicator(strokeWidth: 1.6, color: ink)))
                            : Icon(Icons.radio_button_unchecked_rounded, size: 14, color: c.textTertiary),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(item.text,
                        style: TextStyle(fontSize: 12.5, height: 1.5, color: item.done ? c.textTertiary : c.textSecondary)),
                  ),
                ],
              ),
            ),
        ],
      );
    }
    if (s.group == 'approvals') {
      final body = text?.trim() ?? '';
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (body.isNotEmpty)
            CollapsibleApprovalText.shouldCollapse(body)
                ? CollapsibleApprovalText(text: body, prefix: r'$ ')
                : TerminalBlock(command: body, cwd: s.attr('cwd'), status: s.status, initiallyOpen: false),
          if (s.attributes['decision'] != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('决定：${s.attributes['decision']}', style: TextStyle(fontSize: 12, color: c.textSecondary)),
            ),
          if (s.status.isLive) ApprovalActions(room: room, approvalId: s.attr('approvalId')),
        ],
      );
    }
    if (s.group == 'changes') {
      final structured = s.attributes['files'];
      final files = structured is List
          ? [for (final f in structured) if (f is Map) DiffFile.fromJson(f.cast<String, Object?>())]
          : (text == null ? const <DiffFile>[] : parseDiffFiles(text));
      if (loading) return TypingDots(color: c.textTertiary, size: 4);
      if (files.isEmpty) return Text('没有可显示的差异', style: TextStyle(fontSize: 12, color: c.textTertiary));
      return DiffFilesView(files: files, initiallyOpen: true);
    }
    final a = actionOf(s);
    final argEntries = stepArgumentEntries(s);
    if (a != null) {
      if (a.kind == ActionKind.edit && text != null) {
        final files = parseDiffFiles(text);
        if (files.isNotEmpty && files.any((f) => f.patch.isNotEmpty)) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (argEntries.isNotEmpty) _ArgSummaryBox(entries: argEntries),
              DiffFilesView(files: files, initiallyOpen: true),
            ],
          );
        }
      }
      final app = AppScope.read(context);
      final pid = app.roomById(room.roomId)?.projectId ?? app.projectId;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (argEntries.isNotEmpty) _ArgSummaryBox(entries: argEntries),
          if (a.paths.isNotEmpty && !a.isCommand)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Column(children: [
                for (final path in a.paths)
                  Builder(builder: (context) {
                    final resolved = resolveFileRef(
                      app,
                      rawPath: path,
                      room: room,
                      preferredProjectId: pid,
                      cwd: a.cwd ?? p.panel?.run.cwd,
                    );
                    final target = PreviewTarget.fromResolved(resolved);
                    return FileRow(
                      path: resolved.displayPath,
                      ops: {FileOp.read},
                      trailing: target == null ? null : _FileQuickActions(target: target),
                      onSecondaryTapDown: (d) => showFileContextMenu(context, d.globalPosition, ref: resolved, target: target),
                    );
                  }),
              ]),
            ),
          if (a.isCommand || a.kind == ActionKind.mcp || (text?.trim().isNotEmpty ?? false) || loading)
            TerminalBlock(
              command: a.isCommand ? a.command! : (a.kind == ActionKind.mcp ? (a.tool ?? s.title) : s.title),
              label: a.kind == ActionKind.mcp ? (a.server ?? 'mcp') : (a.isCommand ? null : '·'),
              cwd: a.cwd,
              exitCode: a.exitCode,
              durationMs: a.durationMs,
              status: s.status,
              output: text,
              loading: loading,
              truncated: s.truncated,
              onLoadMore: more,
            ),
        ],
      );
    }
    // 运行类：失败原因、换模型、整理上下文
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (argEntries.isNotEmpty) _ArgSummaryBox(entries: argEntries),
        Text(
          (text ?? s.title).trim(),
          style: TextStyle(fontSize: 12.5, height: 1.5, color: s.status.isBad ? c.danger : c.textSecondary),
        ),
      ],
    );
  }
}

/// 指令页的一条命令：终端样式 + 审批结果。
class _CommandBlock extends StatelessWidget {
  const _CommandBlock({
    required this.p,
    required this.room,
    required this.step,
    required this.action,
    required this.approvals,
  });

  final TurnProcess p;
  final RoomController room;
  final ProcessStep step;
  final StepAction action;
  final List<ProcessStep> approvals;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = step;
    final a = action;
    final text = p.textOf(s.id);
    final loading = s.hasText && text == null && !p.failedDetails.contains(s.id);
    if (loading) WidgetsBinding.instance.addPostFrameCallback((_) => p.ensureDetail(s));
    final approval = approvals.where((x) => x.parentId == s.id).lastOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TerminalBlock(
          command: a.isCommand ? a.command! : (a.tool ?? s.title),
          label: a.kind == ActionKind.mcp ? (a.server ?? 'mcp') : null,
          cwd: a.cwd,
          exitCode: a.exitCode,
          durationMs: a.durationMs,
          status: s.status,
          output: text,
          loading: loading,
          truncated: s.truncated,
          initiallyOpen: s.status.isLive || a.failed || s.status.isBad,
          onLoadMore: p.details[s.id]?.nextOffset != null ? () => p.loadDetail(s.id, more: true) : null,
        ),
        if (approval != null)
          Padding(
            padding: const EdgeInsets.only(top: 4, left: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(Icons.front_hand_outlined, size: 13, color: approval.status.isLive ? c.warning : c.textTertiary),
                    const SizedBox(width: 6),
                    Text(
                      approval.status.isLive
                          ? '等待你审批'
                          : approval.status == StepStatus.done
                              ? '已批准'
                              : approval.status.label,
                      style: TextStyle(fontSize: 11.5, color: approval.status.isLive ? c.warning : c.textTertiary),
                    ),
                  ],
                ),
                if (approval.status.isLive) ApprovalActions(room: room, approvalId: approval.attr('approvalId')),
              ],
            ),
          ),
      ],
    );
  }
}

class _FileTouchRow extends StatefulWidget {
  const _FileTouchRow({super.key, required this.file, this.initiallyOpen = false});
  final FileTouch file;
  final bool initiallyOpen;

  @override
  State<_FileTouchRow> createState() => _FileTouchRowState();
}

class _FileTouchRowState extends State<_FileTouchRow> {
  late bool _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final f = widget.file;
    final patch = f.patches.join('\n');
    final resolved = resolveFileRef(app, rawPath: f.path, label: f.name, preferredProjectId: app.projectId);
    final target = PreviewTarget.fromResolved(resolved);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FileRow(
          path: resolved.displayPath,
          oldPath: f.oldPath,
          ops: f.ops,
          additions: f.additions,
          deletions: f.deletions,
          open: _open,
          trailing: target == null ? null : _FileQuickActions(target: target),
          onTap: patch.isEmpty ? null : () => setState(() => _open = !_open),
          onSecondaryTapDown: (d) => showFileContextMenu(context, d.globalPosition, ref: resolved, target: target),
        ),
        AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topLeft,
          child: _open && patch.isNotEmpty
              ? Container(
                  margin: const EdgeInsets.fromLTRB(8, 2, 0, 10),
                  decoration: BoxDecoration(color: context.colors.codeBg, borderRadius: BorderRadius.circular(10)),
                  child: BoundedScrollArea(maxHeight: 420, padding: const EdgeInsets.all(4), child: DiffView(diff: patch)),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

/// 0.7.0 去重后的回合文件证据行：支持待审提案标记、重命名、缺失统计提示与分页懒加载补丁。
class _TurnFileRow extends StatefulWidget {
  const _TurnFileRow({super.key, required this.p, required this.file, this.initiallyOpen = false});
  final TurnProcess p;
  final TurnFileEvidence file;
  final bool initiallyOpen;

  @override
  State<_TurnFileRow> createState() => _TurnFileRowState();
}

class _TurnFileRowState extends State<_TurnFileRow> {
  late bool _open = widget.initiallyOpen && widget.file.patchLength > 0;

  @override
  void initState() {
    super.initState();
    if (_open && !widget.p.filePatches.containsKey(widget.file.id)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(widget.p.loadFilePatch(widget.file));
      });
    }
  }

  @override
  void didUpdateWidget(covariant _TurnFileRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_open &&
        widget.file.patchLength > 0 &&
        (oldWidget.file.id != widget.file.id ||
            oldWidget.file.patchVersion != widget.file.patchVersion ||
            !widget.p.filePatches.containsKey(widget.file.id)) &&
        !widget.p.filePatchLoading.contains(widget.file.id) &&
        !widget.p.filePatchFailed.contains(widget.file.id)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(widget.p.loadFilePatch(widget.file));
      });
    }
  }

  static Set<FileOp> _opsFrom(List<String> raw) {
    final out = <FileOp>{};
    for (final s in raw) {
      switch (s) {
        case 'read':
          out.add(FileOp.read);
        case 'create' || 'add' || 'added':
          out.add(FileOp.create);
        case 'delete' || 'deleted' || 'remove':
          out.add(FileOp.delete);
        case 'rename' || 'move' || 'renamed':
          out.add(FileOp.rename);
        case 'edit' || 'modify' || 'update' || 'patch':
          out.add(FileOp.edit);
      }
    }
    return out;
  }

  void _toggle() {
    final next = !_open;
    setState(() => _open = next);
    if (next && !widget.p.filePatches.containsKey(widget.file.id)) {
      unawaited(widget.p.loadFilePatch(widget.file));
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final f = widget.file;
    final p = widget.p;
    final patch = p.filePatches[f.id];
    final loading = p.filePatchLoading.contains(f.id);
    final failed = p.filePatchFailed.contains(f.id);
    final hasPatch = f.patchLength > 0;
    final pid = f.projectId ?? app.roomById(p.roomId)?.projectId ?? app.projectId;
    final resolved = resolveFileRef(
      app,
      rawPath: f.path,
      label: f.name,
      preferredProjectId: pid,
      projectPath: f.projectPath,
      cwd: p.panel?.run.cwd,
    );
    final target = f.exists == false ? null : PreviewTarget.fromResolved(resolved);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FileRow(
          path: resolved.displayPath,
          oldPath: f.oldPath,
          ops: _opsFrom(f.operations),
          additions: f.additions ?? 0,
          deletions: f.deletions ?? 0,
          open: _open,
          trailing: target == null ? null : _FileQuickActions(target: target),
          onTap: hasPatch ? _toggle : null,
          onSecondaryTapDown: (d) => showFileContextMenu(context, d.globalPosition, ref: resolved, target: target),
        ),
        if (f.proposed || !f.statsComplete || f.basis == 'proposal')
          Padding(
            padding: const EdgeInsets.only(left: 33, bottom: 4),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                if (f.proposed || f.basis == 'proposal') Tag('提案未落盘', color: c.warning),
                if (!f.statsComplete) Tag('行统计未完整', color: c.textTertiary),
              ],
            ),
          ),
        AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topLeft,
          child: _open && hasPatch
              ? Container(
                  margin: const EdgeInsets.fromLTRB(8, 2, 0, 10),
                  decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(10)),
                  child: failed && patch == null
                      ? Padding(
                          padding: const EdgeInsets.all(10),
                          child: TextButton(
                            onPressed: () => p.loadFilePatch(f),
                            child: const Text('读取差异失败 · 重试'),
                          ),
                        )
                      : patch == null || (loading && patch.text.isEmpty)
                          ? Padding(padding: const EdgeInsets.all(12), child: TypingDots(color: c.textTertiary, size: 4))
                          : BoundedScrollArea(
                              maxHeight: 420,
                              padding: const EdgeInsets.all(4),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  DiffView(diff: patch.text),
                                  if (patch.nextOffset != null)
                                    Align(
                                      alignment: Alignment.centerLeft,
                                      child: TextButton(
                                        onPressed: loading ? null : () => p.loadFilePatch(f, more: true),
                                        child: Text(loading ? '正在加载更多差异…' : '继续加载差异'),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

/// 详情页顶部“跟随最新”自动滚动开关。
class _FollowTogglePill extends StatelessWidget {
  const _FollowTogglePill({required this.active, required this.onTap, this.compact = false});
  final bool active;
  final VoidCallback onTap;

  /// 窄屏只显示图标（说明在长按提示里）。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = active ? c.accent : c.textSecondary;
    return Pressable(
      onTap: onTap,
      tooltip: active ? '已开启：新步骤到达时自动滚到最底部（点击关闭）' : '开启：保持自动滚动到最新步骤与消息',
      pressScale: 0.95,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4.5),
        decoration: BoxDecoration(
          color: active
              ? c.accent.withValues(alpha: hi ? 0.22 : 0.14)
              : (hi ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04))),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: active ? c.accent.withValues(alpha: 0.45) : c.paneBorder),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.vertical_align_bottom_rounded, size: compact ? 16 : 13.5, color: fg),
            if (!compact) ...[
              const SizedBox(width: 4),
              Text('跟随最新', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: fg)),
            ],
          ],
        ),
      ),
    );
  }
}

/// 文件行上的快捷操作：预览、下载、本机打开所在位置。
class _FileQuickActions extends StatelessWidget {
  const _FileQuickActions({required this.target});
  final PreviewTarget target;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconAction(
          icon: Icons.preview_outlined,
          size: 24,
          iconSize: 13.5,
          tooltip: '预览文件',
          onTap: () => showFilePreviewSheet(context, target),
        ),
        IconAction(
          icon: Icons.download_rounded,
          size: 24,
          iconSize: 13.5,
          tooltip: '下载文件',
          onTap: () => downloadPreviewTarget(context, target),
        ),
        if (app.canRevealLocalFiles)
          IconAction(
            icon: Icons.folder_open_rounded,
            size: 24,
            iconSize: 13.5,
            tooltip: '打开文件所在位置',
            onTap: () => revealPreviewTarget(context, target),
          ),
      ],
    );
  }
}

/// 步骤结构化入参/动作摘要盒。
class _ArgSummaryBox extends StatelessWidget {
  const _ArgSummaryBox({required this.entries});
  final List<(String label, String value)> entries;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(9, 6, 9, 6),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.035) : Colors.black.withValues(alpha: 0.025),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Wrap(
        spacing: 12,
        runSpacing: 4,
        children: [
          for (final (k, v) in entries)
            Text.rich(
              TextSpan(children: [
                TextSpan(text: '$k ', style: TextStyle(color: c.textTertiary)),
                TextSpan(text: v, style: monoStyle(context, size: 11, color: c.textSecondary)),
              ]),
              style: const TextStyle(fontSize: 11),
            ),
        ],
      ),
    );
  }
}
